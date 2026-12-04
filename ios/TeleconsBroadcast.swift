// TeleconsBroadcast.swift: the screen broadcast extension (TeleconsBroadcast.appex, in the
// app's PlugIns). It runs while the user shares the screen from the app's share button or
// Control Center, and is a view-only telecons host for the clients paired with this
// device: ReplayKit hands it every screen picture and the apps' audio, it turns the
// picture upright and hands it to the library, and it encodes what the library picks with
// VideoToolbox (TELECONS_BACKEND_APP, include/telecons.h). See TeleconsShareCommon.swift
// for how it and the app share the host's state.
//
// Limits the system sets: a broadcast extension may use about 50 MB of memory, and is
// stopped if it uses more. Pictures are IOSurface-backed, so they don't count much; the
// library, iroh and the encoder's buffers do.
//
// Build: ios/Makefile builds it into the app when given EXT_PROFILE (ios/README.md).

import AVFoundation
import CoreMedia
import ReplayKit
import UIKit
import VideoToolbox

@objc(SampleHandler)
final class SampleHandler: RPBroadcastSampleHandler {
    /// Set and cleared on the main queue, read on ReplayKit's too.
    private var host: ShareHost? {
        get { hostLock.lock(); defer { hostLock.unlock() }; return _host }
        set { hostLock.lock(); _host = newValue; hostLock.unlock() }
    }
    private var _host: ShareHost?
    private let hostLock = NSLock()
    private let encoder = AppEncoder()
    private let rotator = Rotator()
    private let audio = AudioFeed()
    private var heartbeat: DispatchSourceTimer?
    private var viewers: [OpaquePointer: String] = [:]

    override func broadcastStarted(withSetupInfo _: [String: NSObject]?) {
        onMain { self.start() }
    }

    private func start() {
        guard let dir = ShareLink.stateDir() else {
            return stop(because: "This build has no App Group, so the broadcast can't share the device's key with the app (ios/README.md).")
        }
        do {
            let h = try ShareHost(stateDir: dir, device: .current, encoder: encoder, encode: { ctx, rq, out in
                guard let ctx, let rq, let out else { return Int32(TELECONS_ENCODE_FAILED) }
                return Unmanaged<AppEncoder>.fromOpaque(ctx).takeUnretainedValue().encode(rq.pointee, out)
            })
            h.onEvent = { [weak self] e in self?.handle(e) }
            host = h
        } catch {
            return stop(because: (error as? ShareError)?.text ?? "\(error)")
        }
        ShareLink.defaults?.removeObject(forKey: ShareLink.errorKey)
        ShareLink.observe(.pairRequest) { [weak self] in self?.beginPairing() }
        ShareLink.observe(.pairCancel) { [weak self] in self?.host?.pairEnd() }
        // The app counts us as sharing while this stays fresh.
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: 2)
        t.setEventHandler { ShareLink.defaults?.set(Date().timeIntervalSince1970, forKey: ShareLink.aliveKey) }
        t.resume()
        heartbeat = t
        publishViewers()
    }

    override func broadcastFinished() {
        onMain { self.shutdown() }
    }

    /// State changes happen on the main queue, where events arrive.
    private func onMain(_ f: () -> Void) {
        if Thread.isMainThread { f() } else { DispatchQueue.main.sync(execute: f) }
    }

    override func processSampleBuffer(_ sb: CMSampleBuffer, with type: RPSampleBufferType) {
        guard let host else { return }
        switch type {
        case .video:
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
            let raw = (CMGetAttachment(sb, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber)?.uint32Value
            let orientation = raw.flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
            guard let upright = rotator.upright(pb, orientation) else { return }
            host.submit(upright)
        case .audioApp:
            audio.convert(sb) { pcm, frames in host.submitAudio(pcm, frames: frames) }
        default:
            break // the microphone is not shared
        }
    }

    private func handle(_ e: telecons_event) {
        guard host != nil else { return } // queued before shutdown: its sessions are gone
        switch Int32(e.type) {
        case TELECONS_EVENT_SESSION_STARTED:
            if let s = e.session { viewers[s] = viewerName(e) }
            publishViewers()
        case TELECONS_EVENT_SESSION_ENDED:
            if let s = e.session {
                viewers.removeValue(forKey: s)
                telecons_session_release(s)
            }
            publishViewers()
        case TELECONS_EVENT_PAIR_CLOSED:
            ShareLink.defaults?.removeObject(forKey: ShareLink.pairKey)
            ShareLink.post(.state)
        default:
            if let text = ShareHost.describe(e) {
                ShareLink.defaults?.set([text, Date().timeIntervalSince1970] as [Any], forKey: ShareLink.pairResultKey)
                ShareLink.post(.state)
            }
        }
    }

    /// The paired name of the device behind a session event, or its ID's start.
    private func viewerName(_ e: telecons_event) -> String {
        let name = cString(e.peer_name)
        return name.isEmpty ? String(cString(e.peer_id).prefix(8)) : name
    }

    private func publishViewers() {
        ShareLink.defaults?.set(Array(viewers.values).sorted(), forKey: ShareLink.viewersKey)
        ShareLink.defaults?.set(Date().timeIntervalSince1970, forKey: ShareLink.aliveKey)
        ShareLink.post(.state)
    }

    private func beginPairing() {
        guard let host else { return }
        switch host.pairBegin() {
        case let .success(w):
            ShareLink.defaults?.set(w.dict, forKey: ShareLink.pairKey)
        case let .failure(err):
            ShareLink.defaults?.removeObject(forKey: ShareLink.pairKey)
            ShareLink.defaults?.set(["Can't pair: \(err.text)", Date().timeIntervalSince1970] as [Any], forKey: ShareLink.pairResultKey)
        }
        ShareLink.post(.state)
    }

    private func shutdown() {
        heartbeat?.cancel()
        heartbeat = nil
        ShareLink.stopObserving()
        // Sessions are released by the host (telecons_host_destroy frees them).
        viewers.removeAll()
        let h = host
        host = nil
        h?.close()
        let d = ShareLink.defaults
        d?.removeObject(forKey: ShareLink.aliveKey)
        d?.removeObject(forKey: ShareLink.viewersKey)
        d?.removeObject(forKey: ShareLink.pairKey)
        ShareLink.post(.state)
    }

    private func stop(because why: String) {
        NSLog("telecons broadcast: %@", why)
        ShareLink.defaults?.set(why, forKey: ShareLink.errorKey)
        onMain { self.shutdown() }
        finishBroadcastWithError(NSError(domain: "telecons", code: 1, userInfo: [NSLocalizedDescriptionKey: why]))
    }
}

// MARK: - Upright pictures

/// ReplayKit's pictures are in the screen's native (portrait) orientation; the attachment
/// says how to turn them. Turned pictures come from a pool, so a rotation allocates
/// nothing once the pool is warm.
final class Rotator {
    private var session: VTPixelRotationSession?
    private var pool: CVPixelBufferPool?
    private var poolKey = (0, 0, OSType(0))

    func upright(_ pb: CVPixelBuffer, _ o: CGImagePropertyOrientation) -> CVPixelBuffer? {
        // How far to turn the picture clockwise so it shows upright (as WebRTC's broadcast
        // extensions read RPVideoSampleOrientationKey).
        let rotation: CFString
        let quarter: Bool
        switch o {
        case .left, .leftMirrored: (rotation, quarter) = (kVTRotation_CW90, true)
        case .right, .rightMirrored: (rotation, quarter) = (kVTRotation_CCW90, true)
        case .down, .downMirrored: (rotation, quarter) = (kVTRotation_180, false)
        default: return pb
        }
        if session == nil {
            var s: VTPixelRotationSession?
            guard VTPixelRotationSessionCreate(allocator: nil, pixelRotationSessionOut: &s) == noErr else { return pb }
            session = s
        }
        guard let session else { return pb }
        VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_Rotation, value: rotation)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let (ow, oh) = quarter ? (h, w) : (w, h)
        guard let out = buffer(ow, oh, CVPixelBufferGetPixelFormatType(pb)) else { return pb }
        guard VTPixelRotationSessionRotateImage(session, from: pb, to: out) == noErr else { return pb }
        return out
    }

    private func buffer(_ w: Int, _ h: Int, _ format: OSType) -> CVPixelBuffer? {
        if pool == nil || poolKey != (w, h, format) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            var p: CVPixelBufferPool?
            // A few in flight at most: the library's newest, the one being encoded, the last.
            let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
            CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &p)
            pool = p
            poolKey = (w, h, format)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        return out
    }
}

// MARK: - Encoder

/// VideoToolbox for the library's on_encode: one compression session, rebuilt when the
/// library says the codec, size or frame rate changed, encoding synchronously (the frame
/// is out before encode returns). Low-latency settings as the macOS host's
/// (platform/host/macos/encode.m): no B-frames, real time, no periodic keyframes, the
/// rate controller's bitrate. Output goes out as Annex B with the parameter sets in band
/// on keyframes. Called on the library's encode thread only.
final class AppEncoder {
    private var session: VTCompressionSession?
    private var hevc = false
    private var bitrate: UInt64 = 0
    private var lastPts: Int64 = .min
    private var scaler: VTPixelTransferSession?
    private var scalePool: CVPixelBufferPool?
    private var scaleKey = (0, 0, OSType(0))
    /// The output, kept until the next call (the library copies it before then).
    private var out = [UInt8]()
    private var outKeyframe = false

    func encode(_ rq: telecons_encode_request, _ result: UnsafeMutablePointer<telecons_encoded>) -> Int32 {
        if rq.reconfigure != 0 || session == nil {
            guard start(rq) else { return Int32(TELECONS_ENCODE_FAILED) }
        }
        guard let session, let raw = rq.image else { return Int32(TELECONS_ENCODE_DROPPED) }
        if rq.bitrate_bps != 0 && rq.bitrate_bps != bitrate {
            bitrate = rq.bitrate_bps
            setRate(session)
        }
        var pb = Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeUnretainedValue()
        if CVPixelBufferGetWidth(pb) != Int(rq.width) || CVPixelBufferGetHeight(pb) != Int(rq.height) {
            guard let scaled = scale(pb, Int(rq.width), Int(rq.height)) else { return Int32(TELECONS_ENCODE_FAILED) }
            pb = scaled
        }
        // Presentation times must rise; a repeated picture carries a new capture time, but
        // make sure.
        let us = max(rq.capture_us, lastPts == .min ? rq.capture_us : lastPts + 1)
        lastPts = us
        let pts = CMTime(value: us, timescale: 1_000_000)
        let props: CFDictionary? = rq.keyframe != 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        var status = Int32(TELECONS_ENCODE_DROPPED)
        out.removeAll(keepingCapacity: true)
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                                 frameProperties: props, infoFlagsOut: nil) { [self] err, flags, sbuf in
            guard err == noErr else { status = Int32(TELECONS_ENCODE_FAILED); return }
            guard let sbuf, !flags.contains(.frameDropped) else { return } // rate control dropped it
            status = annexB(sbuf) ? Int32(TELECONS_ENCODE_OK) : Int32(TELECONS_ENCODE_FAILED)
        }
        guard st == noErr else {
            NSLog("telecons encoder: VTCompressionSessionEncodeFrame %d", st)
            stop()
            return Int32(TELECONS_ENCODE_FAILED)
        }
        // Returns once the frame's output handler has run.
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        if status == Int32(TELECONS_ENCODE_OK) {
            out.withUnsafeBufferPointer { b in
                result.pointee.data = b.baseAddress
                result.pointee.len = b.count
            }
            result.pointee.keyframe = outKeyframe ? 1 : 0
        } else if status < 0 {
            stop()
        }
        return status
    }

    private func start(_ rq: telecons_encode_request) -> Bool {
        stop()
        hevc = rq.codec == UInt32(TELECONS_CODEC_HEVC)
        var spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
        // Rate control built for real-time calls: no frame waits on a VBV fill (H.264 only).
        if !hevc { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(rq.width), height: Int32(rq.height),
                                            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &s)
        guard st == noErr, let s else {
            NSLog("telecons encoder: VTCompressionSessionCreate %d (%ux%u, %@)", st, rq.width, rq.height, hevc ? "HEVC" : "H.264")
            return false
        }
        func set(_ k: CFString, _ v: Any) { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_ProfileLevel, hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, max(rq.fps, 1))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 0)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true)
        session = s
        bitrate = rq.bitrate_bps != 0 ? rq.bitrate_bps : ShareHost.startBitrate
        setRate(s)
        VTCompressionSessionPrepareToEncodeFrames(s)
        lastPts = .min
        return true
    }

    private func setRate(_ s: VTCompressionSession) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        // A cap over one second at 1.5x the average, so a burst can't run far ahead.
        let bytes = Double(bitrate) / 8 * 1.5
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: bytes), NSNumber(value: 1)] as CFArray)
    }

    private func stop() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }

    /// The encoded sample (length-prefixed NAL units) as Annex B into `out`, with the
    /// parameter sets first on a keyframe.
    private func annexB(_ sbuf: CMSampleBuffer) -> Bool {
        guard let fmt = CMSampleBufferGetFormatDescription(sbuf), let block = CMSampleBufferGetDataBuffer(sbuf) else { return false }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[String: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
        outKeyframe = !notSync
        let start: [UInt8] = [0, 0, 0, 1]
        var lengthSize: Int32 = 4
        if outKeyframe {
            var count = 0
            let get = { (i: Int, p: UnsafeMutablePointer<UnsafePointer<UInt8>?>?, n: UnsafeMutablePointer<Int>?, c: UnsafeMutablePointer<Int>?, l: UnsafeMutablePointer<Int32>?) -> OSStatus in
                self.hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: p, parameterSetSizeOut: n, parameterSetCountOut: c, nalUnitHeaderLengthOut: l)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: p, parameterSetSizeOut: n, parameterSetCountOut: c, nalUnitHeaderLengthOut: l)
            }
            guard get(0, nil, nil, &count, &lengthSize) == noErr else { return false }
            for i in 0 ..< count {
                var p: UnsafePointer<UInt8>?
                var n = 0
                guard get(i, &p, &n, nil, nil) == noErr, let p else { return false }
                out += start
                out.append(contentsOf: UnsafeBufferPointer(start: p, count: n))
            }
        }
        let total = CMBlockBufferGetDataLength(block)
        var data = [UInt8](repeating: 0, count: total)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: &data) == noErr else { return false }
        let ls = Int(lengthSize)
        var i = 0
        while i + ls <= total {
            var n = 0
            for k in 0 ..< ls { n = (n << 8) | Int(data[i + k]) }
            i += ls
            guard n > 0, i + n <= total else { return false }
            out += start
            out.append(contentsOf: data[i ..< i + n])
            i += n
        }
        return !out.isEmpty
    }

    /// `pb` scaled to w x h (the rate controller's rung, or a size the stream hasn't caught
    /// up with), from a pool.
    private func scale(_ pb: CVPixelBuffer, _ w: Int, _ h: Int) -> CVPixelBuffer? {
        if scaler == nil {
            var s: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s) == noErr, let s else { return nil }
            VTSessionSetProperty(s, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
            scaler = s
        }
        let format = CVPixelBufferGetPixelFormatType(pb)
        if scalePool == nil || scaleKey != (w, h, format) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
            scalePool = p
            scaleKey = (w, h, format)
        }
        guard let scaler, let scalePool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, scalePool, &out)
        guard let out, VTPixelTransferSessionTransferImage(scaler, from: pb, to: out) == noErr else { return nil }
        return out
    }
}

// MARK: - Audio

/// The apps' audio (RPSampleBufferType.audioApp: 16-bit PCM, often big-endian, at 44.1 or
/// 48 kHz, mono or stereo) as the 48 kHz stereo float the library takes.
final class AudioFeed {
    private var converter: AVAudioConverter?
    private var from: AVAudioFormat?
    private let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!

    func convert(_ sb: CMSampleBuffer, _ emit: (UnsafePointer<Float>, Int) -> Void) {
        guard let desc = CMSampleBufferGetFormatDescription(sb) else { return }
        let fmt = AVAudioFormat(cmAudioFormatDescription: desc)
        if converter == nil || from != fmt {
            converter = AVAudioConverter(from: fmt, to: to)
            from = fmt
        }
        guard let converter else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr else { return }
        let cap = AVAudioFrameCount(Double(frames) * 48_000 / fmt.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: output, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return input
        }
        guard err == nil, output.frameLength > 0, let p = output.floatChannelData?[0] else { return }
        emit(UnsafePointer(p), Int(output.frameLength))
    }
}
