// SPDX-FileCopyrightText: 2024-Present Niklas Hahn
// SPDX-License-Identifier: AGPL-3.0-or-later

// WhatsApp calls through the user's own bridge at home.
//
// The bridge phone runs a calls daemon (tjena_bridge repo: wacall/) with its own
// linked WhatsApp device. tjena talks to it like this:
//
//   tjena ──wss wap.tjena.eu/_tjena/call/v1/app── gateway ── bridge phone ── WhatsApp
//   tjena ════ WebRTC audio + H.264 video (DTLS-SRTP, TURN if needed) ════ bridge phone
//
// The gateway only passes on small JSON messages; media goes straight to the
// phone. tjena always sends the WebRTC offer with all ICE candidates in it.
// Every call has a video channel (also voice calls), so the camera can be
// turned on mid-call without a new offer: the camera track is just swapped in.
// The bridge phone passes the H.264 through to WhatsApp unchanged.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:audio_session/audio_session.dart';
import 'package:collection/collection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:just_audio/just_audio.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

import '../../pages/wa_call/wa_call_page.dart';
import '../../widgets/fluffy_chat_app.dart';
import '../personal_bridge.dart';

/// One ringing WhatsApp call on the bridge phone.
class WaRing {
  final String waCallId;

  /// Own WhatsApp number (digits) that is being called.
  final String account;
  final String peer;
  final String? peerPn;
  final String? peerLid;
  final bool video;
  WaRing.fromJson(Map<String, dynamic> j)
    : waCallId = j['wa_call_id'] as String? ?? '',
      account = j['account'] as String? ?? '',
      peer = j['peer'] as String? ?? '',
      peerPn = j['peer_pn'] as String?,
      peerLid = j['peer_lid'] as String?,
      video = j['video'] == true;

  Set<String> get ids =>
      {peer, ?peerPn, ?peerLid}.where((s) => s.isNotEmpty).toSet();
}

enum WaCallPhase { starting, calling, ringing, connecting, active, ended }

/// The call currently in progress.
class WaCall extends ChangeNotifier {
  final String id;
  final bool outgoing;
  final String title;
  final Room? room;
  final String? waCallId;

  /// Own WhatsApp number (digits) the call goes through.
  final String? account;
  WaCallPhase phase = WaCallPhase.starting;
  String? endReason;
  String? error;
  DateTime? activeSince;
  bool muted = false;
  bool speaker = false;
  bool _ended = false;

  /// The call can carry video (the bridge phone and this device do H.264).
  bool videoPossible = false;

  /// Our camera is on.
  bool cameraOn = false;
  bool frontCamera = true;

  /// The WhatsApp peer's camera is on, and how to turn its picture upright
  /// (quarter turns clockwise).
  bool peerVideo = false;
  int peerOrientation = 0;

  /// The peer asks to switch this voice call to video.
  bool upgradeRequested = false;

  /// We asked the peer to switch to video and wait for the answer.
  bool upgradePending = false;

  RTCPeerConnection? pc;
  MediaStream? local;
  MediaStream? camera;
  RTCRtpSender? videoSender;
  final localRenderer = RTCVideoRenderer();
  final remoteRenderer = RTCVideoRenderer();

  bool get showsVideo => cameraOn || peerVideo;

  WaCall({
    required this.id,
    required this.outgoing,
    required this.title,
    this.room,
    this.waCallId,
    this.account,
  });

  bool get ended => _ended;

  void changed() => notifyListeners();

  /// Called on every phase change (call tones).
  void Function(WaCallPhase from, WaCallPhase to)? onPhase;

  void _set(WaCallPhase p, {String? reason, String? error}) {
    if (_ended) return;
    // Phases only go forward: a late "connecting" must not hide that the
    // call is already active.
    if (p.index < phase.index) return;
    if (p == WaCallPhase.active && phase != WaCallPhase.active) {
      activeSince = DateTime.now();
    }
    final from = phase;
    phase = p;
    if (from != p) onPhase?.call(from, p);
    if (reason != null) endReason = reason;
    if (error != null) this.error = error;
    if (p == WaCallPhase.ended) _ended = true;
    notifyListeners();
  }
}

class WaCallService {
  static WaCallService? _instance;
  static WaCallService? get instance => _instance;

  final Client client;
  WebSocket? _ws;
  Completer<void>? _connecting;
  StreamSubscription? _timelineSub;
  AppLifecycleListener? _lifecycle;
  Timer? _idleClose;

  /// Whether the bridge phone's calls daemon is connected to the gateway.
  final phoneOnline = ValueNotifier<bool?>(null);
  final ringing = ValueNotifier<List<WaRing>>([]);
  final current = ValueNotifier<WaCall?>(null);

  final _sdpWaiters = <String, Completer<Map<String, dynamic>>>{};
  final _shownRings = <String>{};

  /// No UI (the push isolate only watches whether a call still rings).
  final bool _headless;
  bool _gotStatus = false;

  /// A ring the system call screen already answered or declined, handled
  /// as soon as the bridge reports it.
  ({String roomId, bool answer, bool video, DateTime until})? _fromCallKit;

  WaCallService._(this.client, {bool headless = false}) : _headless = headless;

  /// The bridge's "Incoming call" notice (bridgev2 action message), fresh
  /// enough to still be ringing.
  static bool isIncomingCallNotice(Event e) {
    if (e.senderId == e.room.client.userID) return false;
    final action = e.content['com.beeper.action_message'];
    if (action is! Map || action['type'] != 'call') return false;
    return DateTime.now().difference(e.originServerTs) <
        const Duration(seconds: 90);
  }

  /// What tjena shows for the bridge's call notice. The bridge (unmodified
  /// mautrix-whatsapp) says "Use the WhatsApp app to answer", which isn't true
  /// for chats of the own bridge: tjena rings and can answer. Null for other
  /// events and for other bridges' chats.
  static String? noticeText(Event e) {
    final action = e.content['com.beeper.action_message'];
    if (action is! Map || action['type'] != 'call') return null;
    if (callTarget(e.room) == null) return null;
    return action['call_type'] == 'video'
        ? 'Incoming WhatsApp video call'
        : 'Incoming WhatsApp call';
  }

  static bool isVideoCallNotice(Event e) =>
      (e.content['com.beeper.action_message'] as Map?)?['call_type'] == 'video';

  /// Whether [r] rings in the chat [roomId]. Compares with that chat's own
  /// WhatsApp ID, so it works even if other chats aren't loaded yet.
  bool _ringIsFor(WaRing r, String roomId) {
    final target = _targetOf(roomId);
    return target != null && r.ids.contains(target);
  }

  String? _targetOf(String roomId) {
    final room = client.getRoomById(roomId);
    return room == null ? null : callTarget(room);
  }

  /// Accept was tapped on the system call screen for the chat [roomId].
  void answerFromCallKit(String roomId, {bool video = false}) =>
      unawaited(_handleFromCallKit(roomId, answer: true, video: video));

  /// Decline was tapped on the system call screen for the chat [roomId].
  void declineFromCallKit(String roomId) =>
      unawaited(_handleFromCallKit(roomId, answer: false, video: false));

  Future<void> _handleFromCallKit(
    String roomId, {
    required bool answer,
    required bool video,
  }) async {
    // Accept can arrive twice (the call screen's event and the app start).
    if (current.value != null) return;
    // Remember it right away: if the bridge reports the ring while the chats
    // are still loading, _showIncoming handles it instead of ringing again.
    final pending = _fromCallKit = (
      roomId: roomId,
      answer: answer,
      video: video,
      until: DateTime.now().add(const Duration(seconds: 60)),
    );
    // Accepting on the lock screen often starts tjena from scratch: the
    // chats aren't loaded yet, and their m.bridge state (what callTarget
    // reads) only comes with postLoad.
    await client.roomsLoading;
    final room = client.getRoomById(roomId);
    await room?.postLoad();
    if (_fromCallKit != pending) return; // already handled
    final known = ringing.value.firstWhereOrNull((r) => _ringIsFor(r, roomId));
    if (known != null) {
      _fromCallKit = null;
      _shownRings.add(known.waCallId);
      answer
          ? unawaited(_answerAndShow(known, video: video, room: room))
          : unawaited(reject(known));
      return;
    }
    unawaited(checkRinging());
  }

  Future<void> _answerAndShow(
    WaRing r, {
    bool video = false,
    Room? room,
  }) async {
    room ??= _roomForPeer(r);
    final title =
        room?.getLocalizedDisplayname() ?? _pretty(r.peerPn ?? r.peer);
    try {
      final future = answer(r, title: title, room: room, video: video);
      final call = current.value;
      if (call != null) unawaited(_showCallPage(call));
      await future;
    } catch (e) {
      Logs().w('[WaCall] answering from the call screen failed', e);
    }
  }

  /// Opens the call screen for [call]. Answered on the lock screen, tjena's
  /// window may not be drawn yet (no navigator): wait for it.
  Future<void> _showCallPage(WaCall call) async {
    NavigatorState? nav;
    for (var i = 0; i < 100 && !call.ended; i++) {
      nav = FluffyChatApp.router.routerDelegate.navigatorKey.currentState;
      if (nav != null) break;
      await Future.delayed(const Duration(milliseconds: 200));
    }
    if (nav == null || call.ended) return;
    await nav.push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => WaCallPage(service: this, call: call),
      ),
    );
  }

  /// Push isolate: returns once the bridge no longer reports a call ringing
  /// in [room] (ended, answered elsewhere, declined), or after [timeout].
  /// [onRing] gets the ring once seen (to decline it from the call screen).
  static Future<void> waitWhileRinging(
    Client client,
    Room room, {
    Duration timeout = const Duration(seconds: 60),
    void Function(WaCallService service, WaRing ring)? onRing,
  }) async {
    final target = callTarget(room);
    if (target == null) return;
    final s = WaCallService._(client, headless: true);
    final done = Completer<void>();
    WaRing? seen;
    void check() {
      final now = s.ringing.value.firstWhereOrNull(
        (r) => r.ids.contains(target),
      );
      if (now != null) {
        if (seen == null) onRing?.call(s, now);
        seen = now;
      } else if ((seen != null ||
              (s._gotStatus && s.phoneOnline.value == true)) &&
          !done.isCompleted) {
        done.complete();
      }
    }

    s.ringing.addListener(check);
    try {
      await s._ensureConnected();
      s._send({'type': 'status'});
      await done.future.timeout(timeout, onTimeout: () {});
    } catch (e) {
      Logs().w('[WaCall] cannot watch the ringing call: $e');
    } finally {
      s.ringing.removeListener(check);
      await s._ws?.close();
    }
  }

  /// Starts listening for WhatsApp call notices. Safe to call repeatedly.
  static WaCallService start(Client client) {
    final existing = _instance;
    if (existing != null && existing.client == client) return existing;
    existing?._dispose();
    final s = WaCallService._(client);
    s._timelineSub = client.onTimelineEvent.stream.listen(s._onEvent);
    // Rings that came in while tjena was in the background: show them once
    // tjena is in front, unless the system call screen answered them by then.
    s._lifecycle = AppLifecycleListener(
      onResume: () => Timer(const Duration(milliseconds: 800), () {
        if (_instance == s) s.ringing.value.forEach(s._showIncoming);
      }),
    );
    // Matching a ring to its chat needs the chats' m.bridge state.
    unawaited(WaAccounts.ensureLoaded(client));
    return _instance = s;
  }

  void _dispose() {
    _timelineSub?.cancel();
    _lifecycle?.dispose();
    _ws?.close();
  }

  // ------------------------------------------------------------- rooms

  static String? channelId(Room room) {
    for (final type in const ['m.bridge', 'uk.half-shot.bridge']) {
      final states = room.states[type];
      if (states == null || states.isEmpty) continue;
      final content = states.values.first.content;
      final id = (content['channel'] as Map?)?['id'];
      if (id is String) return id;
    }
    return null;
  }

  /// A 1:1 WhatsApp chat of the user's own bridge: what to call.
  static String? callTarget(Room room) {
    final info = RoomBridgeInfo.of(room);
    if (info == null || !info.isOwnBridge(room.client)) return null;
    final id = channelId(room);
    if (id == null) return null;
    if (id.endsWith('@s.whatsapp.net') || id.endsWith('@lid')) return id;
    return null;
  }

  /// The own WhatsApp account (phone digits, the bridge login ID) a portal
  /// belongs to.
  static String? account(Room room) => WaAccounts.of(room);

  /// The chat of the caller, in the account that is being called.
  Room? _roomForPeer(WaRing r) {
    final ids = r.ids;
    final matches = client.rooms.where((room) {
      final c = callTarget(room);
      return c != null && ids.contains(c);
    }).toList();
    return matches.firstWhereOrNull((room) => account(room) == r.account) ??
        (matches.length == 1 ? matches.single : null);
  }

  /// Label of an own WhatsApp account, shown when the user has more than one.
  String? accountLabel(String? acct) {
    if (acct == null || acct.isEmpty) return null;
    if (WaAccounts.known(client).length < 2) return null;
    return WaAccounts.label(acct);
  }

  // ------------------------------------------------------------- signalling

  String get _gateway {
    final g = WhatsAppBridgeConfig.of(client).gateway;
    return g.endsWith('/') ? g.substring(0, g.length - 1) : g;
  }

  Future<void> _ensureConnected() async {
    if (_ws != null && _ws!.readyState == WebSocket.open) return;
    if (_connecting != null) return _connecting!.future;
    final done = _connecting = Completer<void>();
    try {
      final token = await PersonalBridgeApi.openIdToken(client);
      // The bridge in use: your own, or a family member's you are on.
      final cfg = WhatsAppBridgeConfig.of(client);
      final slot = cfg.usesOwn && cfg.slot != null
          ? '?slot=${Uri.encodeQueryComponent(cfg.slot!)}'
          : '';
      final url =
          '${_gateway.replaceFirst('https://', 'wss://').replaceFirst('http://', 'ws://')}/_tjena/call/v1/app$slot';
      final ws = await WebSocket.connect(
        url,
        headers: {'Authorization': 'Bearer openid:$token'},
      ).timeout(const Duration(seconds: 15));
      ws.pingInterval = const Duration(seconds: 25);
      _ws = ws;
      final firstNotice = Completer<void>();
      ws.listen(
        (data) {
          if (data is! String) return;
          try {
            final m = jsonDecode(data) as Map<String, dynamic>;
            if (m['type'] == 'phone' && !firstNotice.isCompleted) {
              firstNotice.complete();
            }
            _onMessage(m);
          } catch (e, s) {
            Logs().w('[WaCall] bad message', e, s);
          }
        },
        onDone: () {
          if (_ws == ws) _ws = null;
          phoneOnline.value = null;
        },
        onError: (_) {},
        cancelOnError: true,
      );
      await firstNotice.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
      done.complete();
    } catch (e) {
      done.completeError(e);
      rethrow;
    } finally {
      _connecting = null;
    }
  }

  void _send(Map<String, dynamic> m) {
    final ws = _ws;
    if (ws == null) throw Exception('Not connected to your bridge');
    ws.add(jsonEncode(m));
  }

  /// Closes the signalling connection a while after the last call.
  void _scheduleIdleClose() {
    _idleClose?.cancel();
    _idleClose = Timer(const Duration(minutes: 2), () {
      if (current.value == null && ringing.value.isEmpty) {
        _ws?.close();
        _ws = null;
      }
    });
  }

  void _onMessage(Map<String, dynamic> m) {
    switch (m['type']) {
      case 'phone':
        phoneOnline.value = m['online'] == true;
        if (m['online'] == true) {
          try {
            _send({'type': 'status'});
          } catch (_) {}
        }
        break;
      case 'status':
        _gotStatus = true;
        final calls = (m['calls'] as List? ?? [])
            .map((c) => WaRing.fromJson((c as Map).cast<String, dynamic>()))
            .toList();
        ringing.value = calls;
        calls.forEach(_showIncoming);
        break;
      case 'incoming':
        final r = WaRing.fromJson((m['call'] as Map).cast<String, dynamic>());
        ringing.value = [
          ...ringing.value.where((x) => x.waCallId != r.waCallId),
          r,
        ];
        _showIncoming(r);
        break;
      case 'incoming_gone':
        final id = m['wa_call_id'];
        ringing.value = ringing.value.where((x) => x.waCallId != id).toList();
        final c = current.value;
        // "answered" goes to all of the user's devices; on the one that
        // answered it only stops the ringing, it doesn't end the call.
        if (c != null &&
            m['reason'] != 'answered' &&
            !c.outgoing &&
            c.waCallId == id &&
            c.phase == WaCallPhase.starting) {
          _end(c, reason: m['reason'] as String? ?? 'gone');
        }
        break;
      case 'sdp':
        _sdpWaiters.remove(m['id'])?.complete(m);
        break;
      case 'video_state':
        final c = current.value;
        if (c == null || c.id != m['id']) return;
        _onVideoState(c, m);
        break;
      case 'state':
        final c = current.value;
        if (c == null || c.id != m['id']) return;
        final st = m['state'] as String?;
        if (st == 'ended') {
          _sdpWaiters
              .remove(c.id)
              ?.completeError(Exception(m['error'] ?? 'Call ended'));
          _end(
            c,
            reason: m['reason'] as String?,
            error: m['error'] as String?,
            notifyPhone: false,
          );
          return;
        }
        final phase = switch (st) {
          'calling' => WaCallPhase.calling,
          'ringing' => WaCallPhase.ringing,
          'accepted' || 'connecting' => WaCallPhase.connecting,
          'active' => WaCallPhase.active,
          _ => null,
        };
        if (phase != null) c._set(phase);
        break;
    }
  }

  // ------------------------------------------------------------- incoming

  Future<void> _onEvent(Event e) async {
    if (e.senderId == client.userID) return;
    final action = e.content['com.beeper.action_message'];
    if (action is! Map || action['type'] != 'call') return;
    final age = DateTime.now().difference(e.originServerTs);
    if (age > const Duration(minutes: 1)) return;
    final room = e.room;
    await room.postLoad();
    if (callTarget(room) == null) return;
    // The bridge says a WhatsApp call is ringing: ask our calls device.
    unawaited(checkRinging());
  }

  /// Opening a chat from the "Incoming call" notification: pick it up here.
  void checkRoom(Room room) {
    final last = room.lastEvent;
    if (last == null) return;
    unawaited(_onEvent(last));
  }

  Future<void> checkRinging() async {
    try {
      await _ensureConnected();
      _send({'type': 'status'});
      _scheduleIdleClose();
    } catch (e) {
      Logs().w('[WaCall] cannot reach the bridge for incoming calls: $e');
    }
  }

  void _showIncoming(WaRing r) {
    if (_headless) return;
    if (current.value != null || _shownRings.contains(r.waCallId)) return;
    final pending = _fromCallKit;
    if (pending != null &&
        DateTime.now().isBefore(pending.until) &&
        (_ringIsFor(r, pending.roomId) ||
            // The chat's WhatsApp ID isn't known (yet): with one ring only,
            // it's the call that was accepted.
            (_targetOf(pending.roomId) == null && ringing.value.length == 1))) {
      _fromCallKit = null;
      _shownRings.add(r.waCallId);
      pending.answer
          ? unawaited(
              _answerAndShow(
                r,
                video: pending.video,
                room: client.getRoomById(pending.roomId),
              ),
            )
          : unawaited(reject(r));
      return;
    }
    // In the background (e.g. phone locked) the system call screen rings.
    // tjena's own ringing screen would wait hidden behind it and ask to
    // answer a second time; it is shown on resume if still ringing.
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    _shownRings.add(r.waCallId);
    final room = _roomForPeer(r);
    final nav = FluffyChatApp.router.routerDelegate.navigatorKey.currentState;
    if (nav == null) return;
    nav.push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => WaIncomingCallPage(
          service: this,
          ring: r,
          title: room?.getLocalizedDisplayname() ?? _pretty(r.peerPn ?? r.peer),
          room: room,
        ),
      ),
    );
  }

  static String _pretty(String jid) {
    final user = jid.split('@').first;
    return jid.endsWith('@s.whatsapp.net') ? '+$user' : 'WhatsApp contact';
  }

  // ------------------------------------------------------------- calls

  static String _newId() {
    final r = Random.secure();
    return List.generate(12, (_) => r.nextInt(36).toRadixString(36)).join();
  }

  /// Calls the WhatsApp contact of [room]. Returns the call (also in [current]).
  Future<WaCall> dial(Room room, {bool video = false}) async {
    final target = callTarget(room);
    if (target == null) {
      throw Exception('This is not a WhatsApp chat of your own bridge');
    }
    final call = WaCall(
      id: _newId(),
      outgoing: true,
      title: room.getLocalizedDisplayname(),
      room: room,
      account: account(room),
    );
    await _startCall(call, {
      'type': 'call',
      'target': target,
      // Call out from the WhatsApp account this chat belongs to.
      if (call.account != null) 'account': call.account,
    }, video: video);
    return call;
  }

  /// Answers a ringing WhatsApp call, with the camera on if [video].
  Future<WaCall> answer(
    WaRing r, {
    required String title,
    Room? room,
    bool video = false,
  }) async {
    final call = WaCall(
      id: _newId(),
      outgoing: false,
      title: title,
      room: room,
      waCallId: r.waCallId,
      account: r.account,
    );
    ringing.value = ringing.value
        .where((x) => x.waCallId != r.waCallId)
        .toList();
    // A video call starts with the peer's camera on.
    call.peerVideo = r.video;
    await _startCall(call, {
      'type': 'answer',
      'wa_call_id': r.waCallId,
    }, video: video && r.video);
    return call;
  }

  Future<void> reject(WaRing r) async {
    ringing.value = ringing.value
        .where((x) => x.waCallId != r.waCallId)
        .toList();
    try {
      await _ensureConnected();
      _send({'type': 'reject', 'wa_call_id': r.waCallId});
    } catch (_) {}
    _scheduleIdleClose();
  }

  Future<void> _startCall(
    WaCall call,
    Map<String, dynamic> request, {
    bool video = false,
  }) async {
    if (current.value != null && !current.value!.ended) {
      throw Exception('Another call is in progress');
    }
    current.value = call;
    call.onPhase = (from, to) => _callSounds(call, from, to);
    // Keeps the microphone working when the screen locks (Android silences
    // apps in the background otherwise). Stopped by "callEnded".
    if (Platform.isAndroid) {
      _lockScreen
          .invokeMethod<void>('callStarted', {'title': call.title})
          .catchError((_) {});
    }
    try {
      // Independent steps run at the same time: the bridge connection, the
      // TURN servers and the microphone.
      final connected = _ensureConnected();
      // Awaited below; this only keeps an early failure from being reported
      // as unhandled while the other steps run.
      unawaited(connected.catchError((_) {}));
      final turnFuture = _iceServers();
      await _audioStart(call);
      await call.localRenderer.initialize();
      await call.remoteRenderer.initialize();
      final micFuture = navigator.mediaDevices.getUserMedia({
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
          'autoGainControl': true,
        },
        'video': false,
      });
      unawaited(micFuture.then((_) {}, onError: (_) {}));
      try {
        await connected;
      } catch (_) {
        unawaited(micFuture.then((m) => m.dispose(), onError: (_) {}));
        rethrow;
      }
      if (phoneOnline.value != true) {
        unawaited(micFuture.then((m) => m.dispose(), onError: (_) {}));
        throw Exception(
          'Your bridge phone is not reachable. Check that calls are turned on in the tjena Bridge app.',
        );
      }
      final turn = await turnFuture;
      final pc = call.pc = await createPeerConnection({
        'iceServers': turn,
        'sdpSemantics': 'unified-plan',
      });
      pc.onConnectionState = (s) {
        if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          _end(call, reason: 'connection_failed');
        } else if (s ==
            RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          // Android may switch the audio route when call audio starts:
          // keep the speaker choice.
          unawaited(setSpeaker(call, call.speaker));
        }
      };
      final local = call.local = await micFuture;
      for (final t in local.getAudioTracks()) {
        await pc.addTrack(t, local);
      }
      // The video channel, also for voice calls: the camera is swapped in
      // when it is turned on.
      final vt = await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv),
      );
      call.videoSender = vt.sender;
      pc.onTrack = (e) {
        if (e.track.kind != 'video') return;
        unawaited(_showRemoteVideo(call, e));
      };
      if (video) await _cameraOn(call);
      final offer = await pc.createOffer({});
      // Don't wait for every candidate (an unreachable TURN address waits
      // for its timeout): a relay candidate always connects, so send soon
      // after the first one.
      final gathered = Completer<void>();
      void finish() {
        if (!gathered.isCompleted) gathered.complete();
      }

      pc.onIceGatheringState = (s) {
        if (s == RTCIceGatheringState.RTCIceGatheringStateComplete) finish();
      };
      pc.onIceCandidate = (c) {
        if ((c.candidate ?? '').contains(' typ relay')) {
          Timer(const Duration(milliseconds: 250), finish);
        }
      };
      await pc.setLocalDescription(offer);
      await gathered.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () {},
      );
      final desc = await pc.getLocalDescription();
      if (call.ended) return;

      final answer = Completer<Map<String, dynamic>>();
      _sdpWaiters[call.id] = answer;
      _send({
        ...request,
        'id': call.id,
        'sdp': desc!.sdp,
        'ice_servers': turn,
        if (call.cameraOn) 'video': true,
      });
      final reply = await answer.future.timeout(const Duration(seconds: 40));
      call.videoPossible = reply['video'] == true;
      if (!call.videoPossible && call.cameraOn) {
        // The bridge phone can't do video (older version, or no H.264 here).
        await _cameraOff(call);
      }
      await pc.setRemoteDescription(
        RTCSessionDescription(reply['sdp'] as String, 'answer'),
      );
      if (call.phase == WaCallPhase.starting) {
        call._set(call.outgoing ? WaCallPhase.calling : WaCallPhase.connecting);
      }
      _watchForAudio(call);
      // Video calls use the loudspeaker, like on WhatsApp. Otherwise keep
      // what the user chose while the call was starting.
      if (call.showsVideo && !call.speaker) await setSpeaker(call, true);
    } catch (e) {
      Logs().w('[WaCall] call failed', e);
      _end(
        call,
        reason: 'error',
        error: e.toString().replaceFirst('Exception: ', ''),
      );
      rethrow;
    }
  }

  List<Map<String, dynamic>>? _turn;
  DateTime _turnUntil = DateTime(0);

  /// Opens the bridge connection and fetches the TURN servers ahead of a
  /// call (while the user picks voice or video), so the call starts faster.
  void prewarm() {
    unawaited(
      _ensureConnected().then((_) => _scheduleIdleClose(), onError: (_) {}),
    );
    unawaited(_iceServers());
  }

  /// Fallback for the "active" state: once the call is answered, audio
  /// arriving from the bridge phone means the call is connected, even if
  /// the bridge's state message is late or missing.
  void _watchForAudio(WaCall call) {
    Timer.periodic(const Duration(seconds: 1), (t) async {
      final pc = call.pc;
      if (call.ended || pc == null || call.phase == WaCallPhase.active) {
        t.cancel();
        return;
      }
      if (call.phase != WaCallPhase.connecting) return;
      try {
        for (final r in await pc.getStats()) {
          if (r.type == 'inbound-rtp' &&
              (r.values['kind'] ?? r.values['mediaType']) == 'audio' &&
              ((r.values['packetsReceived'] as num?) ?? 0) > 10) {
            t.cancel();
            call._set(WaCallPhase.active);
            return;
          }
        }
      } catch (_) {}
    });
  }

  Future<List<Map<String, dynamic>>> _iceServers() async {
    final cached = _turn;
    if (cached != null && DateTime.now().isBefore(_turnUntil)) return cached;
    try {
      final t = await client.getTurnServer();
      _turnUntil = DateTime.now().add(
        Duration(seconds: (t.ttl ~/ 2).clamp(0, 3600)),
      );
      return _turn = [
        {
          'urls': t.uris.map((u) => u.toString()).toList(),
          'username': t.username,
          'credential': t.password,
        },
      ];
    } catch (e) {
      Logs().w('[WaCall] no TURN server: $e');
      return [
        {
          'urls': ['stun:stun.l.google.com:19302'],
        },
      ];
    }
  }

  // ------------------------------------------------------------- call tones

  AudioPlayer? _tones;

  /// Plays call tones as call signalling, so they follow the call's audio
  /// route (earpiece or speaker) instead of the media volume.
  Future<AudioPlayer> _tonePlayer() async {
    final existing = _tones;
    if (existing != null) return existing;
    final p = _tones = AudioPlayer(
      handleInterruptions: false,
      androidApplyAudioAttributes: false,
      handleAudioSessionActivation: false,
    );
    if (Platform.isAndroid) {
      await p.setAndroidAudioAttributes(
        const AndroidAudioAttributes(
          contentType: AndroidAudioContentType.sonification,
          usage: AndroidAudioUsage.voiceCommunicationSignalling,
        ),
      );
    }
    return p;
  }

  /// Plays [asset] from assets/sounds (null: just stop the current tone).
  Future<void> _tone(String? asset, {bool loop = false}) async {
    if (_headless) return;
    try {
      final p = await _tonePlayer();
      await p.stop();
      if (asset == null) return;
      await p.setAudioSource(AudioSource.asset('assets/sounds/$asset'));
      await p.setLoopMode(loop ? LoopMode.all : LoopMode.off);
      unawaited(p.play());
    } catch (e) {
      Logs().w('[WaCall] call tone', e);
    }
  }

  /// Ringback while the other phone rings; a short tone and vibration when
  /// the call connects and when it ends, so you notice without looking.
  void _callSounds(WaCall call, WaCallPhase from, WaCallPhase to) {
    switch (to) {
      case WaCallPhase.ringing when call.outgoing:
        unawaited(_tone('call_wait.mp3', loop: true));
      case WaCallPhase.connecting:
        unawaited(_tone(null));
      case WaCallPhase.active:
        HapticFeedback.mediumImpact();
        unawaited(_tone('call_join.mp3'));
      case WaCallPhase.ended:
        HapticFeedback.mediumImpact();
        unawaited(_tone(from == WaCallPhase.active ? 'call_leave.mp3' : null));
      default:
    }
  }

  void hangup(WaCall call) => _end(call, reason: 'hangup');

  void setMuted(WaCall call, bool muted) {
    call.muted = muted;
    for (final t in call.local?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      t.enabled = !muted;
    }
    call.changed();
  }

  Future<void> setSpeaker(WaCall call, bool on) async {
    call.speaker = on;
    call.changed();
    if (Platform.isAndroid) {
      // LiveKit owns audio routing on Android (it turns flutter_webrtc's
      // routing off), so Helper.setSpeakerphoneOn would do nothing here.
      await lk.AudioManager.instance.setSpeakerOutputPreferred(on);
    } else {
      await Helper.setSpeakerphoneOn(on);
    }
  }

  /// Starts the phone's call audio (communication mode, earpiece first).
  /// LiveKit only does this for its own rooms.
  Future<void> _audioStart(WaCall call) async {
    if (!Platform.isAndroid) return;
    try {
      await lk.AudioManager.instance.setSpeakerOutputPreferred(call.speaker);
      // ignore: invalid_use_of_internal_member
      await lk.AudioManager.instance.applyOptionsForConnect();
    } catch (e) {
      Logs().w('[WaCall] audio session', e);
    }
  }

  /// MainActivity: shown over the lock screen for a call answered there;
  /// "callEnded" returns to the lock screen.
  static const _lockScreen = MethodChannel('tjena.chat/call_manager');

  void _audioStop() {
    if (!Platform.isAndroid) return;
    const MethodChannel(
      'livekit_client',
    ).invokeMethod<void>('stopAndroidAudioSession').catchError((_) {});
  }

  // ------------------------------------------------------------- video

  Future<void> _showRemoteVideo(WaCall call, RTCTrackEvent e) async {
    var stream = e.streams.firstOrNull;
    if (stream == null) {
      stream = await createLocalMediaStream('whatsapp');
      await stream.addTrack(e.track);
    }
    call.remoteRenderer.srcObject = stream;
    call.changed();
  }

  Future<void> _cameraOn(WaCall call) async {
    final cam = await navigator.mediaDevices.getUserMedia({
      'audio': false,
      'video': {
        'facingMode': call.frontCamera ? 'user' : 'environment',
        'width': 640,
        'height': 480,
        'frameRate': 24,
      },
    });
    final track = cam.getVideoTracks().first;
    await call.videoSender?.replaceTrack(track);
    call.camera = cam;
    call.cameraOn = true;
    call.localRenderer.srcObject = cam;
    call.changed();
  }

  Future<void> _cameraOff(WaCall call) async {
    final cam = call.camera;
    call.camera = null;
    call.cameraOn = false;
    call.localRenderer.srcObject = null;
    await call.videoSender?.replaceTrack(null);
    for (final t in cam?.getTracks() ?? <MediaStreamTrack>[]) {
      await t.stop();
    }
    await cam?.dispose();
    call.changed();
  }

  /// Turns our camera on or off. On a voice call, turning it on asks the
  /// peer to switch to video.
  Future<void> setCamera(WaCall call, bool on) async {
    if (call.ended || on == call.cameraOn) return;
    if (on) {
      await _cameraOn(call);
      if (!call.peerVideo) call.upgradePending = true;
      if (!call.speaker) await setSpeaker(call, true);
    } else {
      await _cameraOff(call);
    }
    try {
      _send({'type': 'video', 'id': call.id, 'on': on});
    } catch (e) {
      Logs().w('[WaCall] camera change not sent', e);
    }
    call.changed();
  }

  Future<void> switchCamera(WaCall call) async {
    final track = call.camera?.getVideoTracks().firstOrNull;
    if (track == null) return;
    await Helper.switchCamera(track);
    call.frontCamera = !call.frontCamera;
    call.changed();
  }

  /// Accepts the peer's request to switch to video (and turns our camera on).
  Future<void> acceptVideo(WaCall call) async {
    call.upgradeRequested = false;
    try {
      _send({'type': 'video_accept', 'id': call.id});
    } catch (_) {}
    call.peerVideo = true;
    await setCamera(call, true);
    call.upgradePending = false;
    call.changed();
  }

  void declineVideo(WaCall call) {
    call.upgradeRequested = false;
    call.changed();
  }

  void _onVideoState(WaCall call, Map<String, dynamic> m) {
    if (m['error'] != null) {
      Logs().w('[WaCall] video: ${m['error']}');
    }
    final pv = m['peer_video'];
    if (pv is bool) {
      call.peerVideo = pv;
      if (pv) call.upgradePending = false;
    }
    final o = m['orientation'];
    if (o is int) call.peerOrientation = o & 3;
    switch (m['upgrade']) {
      case 'request':
        if (call.cameraOn) {
          // We already show video: just accept.
          try {
            _send({'type': 'video_accept', 'id': call.id});
          } catch (_) {}
        } else {
          call.upgradeRequested = true;
        }
      case 'accepted':
        call.upgradePending = false;
      case 'rejected' || 'cancelled':
        call.upgradeRequested = false;
        if (call.upgradePending) {
          // The peer said no: WhatsApp won't take our video, so stop the camera.
          call.upgradePending = false;
          unawaited(_cameraOff(call));
        }
    }
    if (call.showsVideo && !call.speaker) unawaited(setSpeaker(call, true));
    call.changed();
  }

  void _end(
    WaCall call, {
    String? reason,
    String? error,
    bool notifyPhone = true,
  }) {
    if (call.ended) return;
    if (notifyPhone) {
      try {
        _send({'type': 'hangup', 'id': call.id});
      } catch (_) {}
    }
    _sdpWaiters.remove(call.id);
    call._set(WaCallPhase.ended, reason: reason, error: error);
    for (final s in [call.local, call.camera]) {
      for (final t in s?.getTracks() ?? <MediaStreamTrack>[]) {
        t.stop();
      }
      s?.dispose();
    }
    call.localRenderer.srcObject = null;
    call.remoteRenderer.srcObject = null;
    // The call screen may still show the renderers for a moment.
    Timer(const Duration(seconds: 3), () {
      call.localRenderer.dispose();
      call.remoteRenderer.dispose();
    });
    call.pc?.close();
    _audioStop();
    _lockScreen.invokeMethod<void>('callEnded').catchError((_) {});
    if (current.value == call) current.value = null;
    _scheduleIdleClose();
  }
}
