import AVFoundation
import Cocoa
import FlutterMacOS
import JavaScriptCore

class MainFlutterWindow: NSWindow {
  private var nativeEdrController: CupoMacNativeEdrController?
  private var jsRuntimeController: CupoMacJsRuntimeController?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.appearance = NSAppearance(named: .darkAqua)
    self.backgroundColor = NSColor(
      red: 0.039,
      green: 0.043,
      blue: 0.055,
      alpha: 1.0
    )

    RegisterGeneratedPlugins(registry: flutterViewController)

    let registrar = flutterViewController.registrar(forPlugin: "CupoNativeEdrPlugin")
    let controller = CupoMacNativeEdrController(messenger: registrar.messenger)
    self.nativeEdrController = controller
    registrar.register(
      CupoMacNativeEdrViewFactory(controller: controller),
      withId: "com.cupox.player/native_edr_view"
    )

    let jsRegistrar = flutterViewController.registrar(forPlugin: "CupoJsRuntimePlugin")
    self.jsRuntimeController = CupoMacJsRuntimeController(messenger: jsRegistrar.messenger)

    super.awakeFromNib()
  }
}

private final class CupoMacNativeEdrView: NSView {
  let playerLayer = AVPlayerLayer()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer = CALayer()
    layer?.backgroundColor = NSColor.black.cgColor
    playerLayer.videoGravity = .resizeAspect
    if #available(macOS 14.0, *) {
      playerLayer.wantsExtendedDynamicRangeContent = true
    }
    layer?.addSublayer(playerLayer)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    playerLayer.frame = bounds
    CATransaction.commit()
  }
}

private final class CupoMacNativeEdrViewFactory: NSObject, FlutterPlatformViewFactory {
  private weak var controller: CupoMacNativeEdrController?

  init(controller: CupoMacNativeEdrController) {
    self.controller = controller
    super.init()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let view = CupoMacNativeEdrView(frame: .zero)
    controller?.attach(layer: view.playerLayer)
    return view
  }
}

private final class CupoMacNativeEdrController: NSObject {
  private let channel: FlutterMethodChannel
  private let player = AVPlayer()
  private weak var attachedLayer: AVPlayerLayer?

  private var timeObserver: Any?
  private var statusObs: NSKeyValueObservation?
  private var bufferEmptyObs: NSKeyValueObservation?
  private var keepUpObs: NSKeyValueObservation?
  private var durationObs: NSKeyValueObservation?
  private var endObserver: NSObjectProtocol?
  private var failedObserver: NSObjectProtocol?

  private var targetSpeed: Float = 1.0
  private var isCompleted = false
  private var didEmitFailure = false
  private var currentGravity: AVLayerVideoGravity = .resizeAspect

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.cupox.player/native_edr_channel",
      binaryMessenger: messenger
    )
    super.init()
    player.automaticallyWaitsToMinimizeStalling = true
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  func attach(layer: AVPlayerLayer) {
    attachedLayer = layer
    layer.videoGravity = currentGravity
    layer.player = player
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "open":
      guard let urlStr = args?["url"] as? String, let url = URL(string: urlStr) else {
        result(FlutterError(code: "INVALID_URL", message: "Invalid stream URL", details: nil))
        return
      }
      let headers = (args?["headers"] as? [String: String]) ?? [:]
      let positionMs = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      let volume = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      let autoplay = (args?["autoplay"] as? Bool) ?? true
      open(
        url: url,
        headers: headers,
        positionMs: positionMs,
        speed: speed,
        volume: volume,
        autoplay: autoplay
      )
      result(nil)
    case "play":
      isCompleted = false
      player.rate = max(0.25, targetSpeed)
      emitState()
      result(nil)
    case "pause":
      player.pause()
      emitState()
      result(nil)
    case "seekTo":
      let ms = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let target = CMTime(value: max(0, ms), timescale: 1000)
      player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
        self?.emitState()
      }
      result(nil)
    case "setSpeed":
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      targetSpeed = max(0.25, min(4.0, speed))
      if player.timeControlStatus == .playing || player.rate > 0 {
        player.rate = targetSpeed
      }
      result(nil)
    case "setVolume":
      let vol = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      player.volume = max(0.0, min(1.0, vol / 100.0))
      result(nil)
    case "setVideoGravity":
      let mode = (args?["mode"] as? String) ?? "fit"
      switch mode {
      case "cover":
        currentGravity = .resizeAspectFill
      case "fill":
        currentGravity = .resize
      default:
        currentGravity = .resizeAspect
      }
      attachedLayer?.videoGravity = currentGravity
      result(nil)
    case "dispose":
      teardownCurrentItem()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func open(
    url: URL,
    headers: [String: String],
    positionMs: Int64,
    speed: Float,
    volume: Float,
    autoplay: Bool
  ) {
    teardownCurrentItem()

    targetSpeed = max(0.25, min(4.0, speed))
    player.volume = max(0.0, min(1.0, volume / 100.0))
    isCompleted = false
    didEmitFailure = false

    let options: [String: Any]? = headers.isEmpty
      ? nil
      : ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let asset = AVURLAsset(url: url, options: options)
    let item = AVPlayerItem(asset: asset)
    if #available(macOS 11.0, *) {
      item.appliesPerFrameHDRDisplayMetadata = true
    }

    attachedLayer?.player = player
    player.replaceCurrentItem(with: item)

    statusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
      guard let self else { return }
      if observed.status == .readyToPlay {
        if positionMs > 0 {
          let target = CMTime(value: positionMs, timescale: 1000)
          self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            if autoplay {
              self.player.rate = self.targetSpeed
            }
            self.emitState()
          }
        } else if autoplay {
          self.player.rate = self.targetSpeed
        }
      } else if observed.status == .failed {
        self.didEmitFailure = true
      }
      self.emitState()
    }

    bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    durationObs = item.observe(\.duration, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }

    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.isCompleted = true
      self?.emitState()
    }

    failedObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.didEmitFailure = true
      self?.emitState()
    }

    let interval = CMTime(seconds: 0.25, preferredTimescale: 1000)
    timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
      self?.emitState()
    }

    if autoplay {
      player.play()
    }
    emitState()
  }

  private func teardownCurrentItem() {
    if let obs = timeObserver {
      player.removeTimeObserver(obs)
      timeObserver = nil
    }
    statusObs?.invalidate()
    statusObs = nil
    bufferEmptyObs?.invalidate()
    bufferEmptyObs = nil
    keepUpObs?.invalidate()
    keepUpObs = nil
    durationObs?.invalidate()
    durationObs = nil
    if let endObs = endObserver {
      NotificationCenter.default.removeObserver(endObs)
      endObserver = nil
    }
    if let failObs = failedObserver {
      NotificationCenter.default.removeObserver(failObs)
      failedObserver = nil
    }
    player.pause()
    player.replaceCurrentItem(with: nil)
    isCompleted = false
    didEmitFailure = false
  }

  private func emitState() {
    let item = player.currentItem
    let currentSec = player.currentTime().seconds
    let posMs = (currentSec.isFinite && currentSec > 0) ? Int64(currentSec * 1000.0) : 0
    let durSec = item?.duration.seconds ?? 0
    let durMs = (durSec.isFinite && durSec > 0) ? Int64(durSec * 1000.0) : 0
    let isPlaying = (player.timeControlStatus == .playing) || (player.rate > 0 && !isCompleted)
    let isBuffering = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate) ||
      (item?.isPlaybackBufferEmpty ?? false && !(item?.isPlaybackLikelyToKeepUp ?? false))
    let failed = didEmitFailure || (item?.status == .failed)
    let errorMsg = item?.error?.localizedDescription ?? ""

    channel.invokeMethod("onState", arguments: [
      "isPlaying": isPlaying,
      "isBuffering": isBuffering,
      "positionMs": posMs,
      "durationMs": durMs,
      "failed": failed,
      "error": errorMsg,
      "completed": isCompleted,
    ])
  }

  deinit {
    teardownCurrentItem()
  }
}

private final class CupoMacJsRuntimeController: NSObject {
  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "com.cupo.x.mac_js_runtime")
  private var contexts: [String: JSContext] = [:]
  private var pendingCalls: [String: FlutterResult] = [:]
  private var timers: [Int32: DispatchWorkItem] = [:]
  private var timerSeq: Int32 = 1
  private var callSeq: Int64 = 1

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.cupo.x/js_runtime",
      binaryMessenger: messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "isAvailable":
      result(true)

    case "createContext":
      let contextId = (args?["contextId"] as? String) ?? ""
      let prelude = (args?["prelude"] as? String) ?? ""
      let initialLocalJson = (args?["initialLocalJson"] as? String) ?? "{}"
      if contextId.isEmpty {
        result(FlutterError(code: "INVALID_ARGS", message: "contextId required", details: nil))
        return
      }
      queue.async { [weak self] in
        guard let self else { return }
        guard let ctx = JSContext() else {
          DispatchQueue.main.async {
            result(FlutterError(code: "JSC_INIT_FAILED", message: "Failed to create JSContext", details: nil))
          }
          return
        }
        ctx.exceptionHandler = { _, _ in }

        // setTimeout & clearTimeout polyfill for JSC
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int32 = { [weak self] fn, delayMs in
          guard let self else { return 0 }
          let tid = self.timerSeq
          self.timerSeq = (self.timerSeq == Int32.max) ? 1 : (self.timerSeq + 1)
          let delay = max(0.0, delayMs.isFinite ? delayMs : 0.0) / 1000.0
          let item = DispatchWorkItem { [weak self] in
            self?.timers.removeValue(forKey: tid)
            fn.call(withArguments: [])
          }
          self.timers[tid] = item
          self.queue.asyncAfter(deadline: .now() + delay, execute: item)
          return tid
        }
        ctx.setObject(setTimeoutBlock, forKeyedSubscript: "setTimeout" as NSString)

        let clearTimeoutBlock: @convention(block) (Int32) -> Void = { [weak self] tid in
          guard let self else { return }
          self.timers.removeValue(forKey: tid)?.cancel()
        }
        ctx.setObject(clearTimeoutBlock, forKeyedSubscript: "clearTimeout" as NSString)

        let nativeReqBlock: @convention(block) (String, String, String) -> Void = { [weak self, weak ctx] reqId, url, optsJson in
          guard let self else { return }
          DispatchQueue.main.async {
            self.channel.invokeMethod("hostReq", arguments: [
              "url": url,
              "optionsJson": optsJson,
            ]) { [weak self, weak ctx] resp in
              let respStr = (resp as? String) ?? "{\"code\":0,\"content\":\"\",\"headers\":{}}"
              self?.queue.async {
                ctx?.objectForKeyedSubscript("__cupoResolveReq")?.call(withArguments: [reqId, respStr])
              }
            }
          }
        }
        ctx.setObject(nativeReqBlock, forKeyedSubscript: "__cupoNativeReq" as NSString)

        let finishBlock: @convention(block) (String, String) -> Void = { [weak self] callId, payload in
          guard let self else { return }
          if let cb = self.pendingCalls.removeValue(forKey: callId) {
            DispatchQueue.main.async {
              cb(payload)
            }
          }
        }
        ctx.setObject(finishBlock, forKeyedSubscript: "__cupoFinish" as NSString)

        ctx.setObject(initialLocalJson, forKeyedSubscript: "__cupoInitLocalJson" as NSString)
        ctx.evaluateScript("try { globalThis.__cupoLocal = JSON.parse(__cupoInitLocalJson || '{}'); } catch (_) { globalThis.__cupoLocal = {}; }")
        ctx.evaluateScript(prelude)
        self.contexts[contextId] = ctx
        DispatchQueue.main.async {
          result(true)
        }
      }

    case "evalAsync":
      let contextId = (args?["contextId"] as? String) ?? ""
      let script = (args?["script"] as? String) ?? ""
      let timeoutMs = (args?["timeoutMs"] as? NSNumber)?.intValue ?? 25000
      queue.async { [weak self] in
        guard let self else { return }
        guard let ctx = self.contexts[contextId] else {
          DispatchQueue.main.async {
            result(FlutterError(code: "NO_CONTEXT", message: "JSContext not found: \(contextId)", details: nil))
          }
          return
        }
        let callId = "c_\(self.callSeq)"
        self.callSeq += 1
        self.pendingCalls[callId] = result

        self.queue.asyncAfter(deadline: .now() + .milliseconds(max(1000, timeoutMs))) { [weak self] in
          guard let self else { return }
          if let cb = self.pendingCalls.removeValue(forKey: callId) {
            let errPayload = "{\"ok\":false,\"error\":\"JS execution timed out\"}"
            DispatchQueue.main.async { cb(errPayload) }
          }
        }

        ctx.setObject(script, forKeyedSubscript: "__cupoPendingScript" as NSString)
        ctx.setObject(callId, forKeyedSubscript: "__cupoPendingCallId" as NSString)
        let runner = """
        (function() {
          var __cid = __cupoPendingCallId;
          var __src = __cupoPendingScript;
          try {
            var __fn = new Function(__src);
            globalThis.__cupoRunAsync(__cid, async function() {
              return await __fn();
            });
          } catch (e) {
            globalThis.__cupoFinish(__cid, JSON.stringify({
              ok: false,
              error: e && e.stack ? String(e.stack) : String(e)
            }));
          }
        })();
        """
        ctx.evaluateScript(runner)
      }

    case "disposeContext":
      let contextId = (args?["contextId"] as? String) ?? ""
      queue.async { [weak self] in
        self?.contexts.removeValue(forKey: contextId)
        DispatchQueue.main.async { result(nil) }
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
