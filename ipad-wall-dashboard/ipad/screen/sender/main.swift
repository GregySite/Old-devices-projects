// Sends the Mac's screen to the iPad's "Screen" app.
// Capture: ScreenCaptureKit (Apple's current method; the old one, used by ffmpeg, returns a frozen image
// on recent macOS). Compression: the Mac's hardware H.264 encoder (VideoToolbox), no B-frames, one key frame
// per second. Sending: raw H.264 stream (Annex B) over TCP to the iPad (port 5000, or the USB relay).
// Usage: screen-sender <host> <port> [width] [bitrate Mbit/s] [frames/s]
import Foundation
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import QuartzCore

let args = CommandLine.arguments
guard args.count >= 3, let port = UInt16(args[2]) else {
    print("usage: screen-sender <host> <port> [width] [bitrate Mbit/s] [frames/s]"); exit(2)
}
let host = args[1]
let width = args.count > 3 ? Int(args[3]) ?? 1600 : 1600
let mbps = args.count > 4 ? Double(args[4]) ?? 6 : 6
let fps = args.count > 5 ? Int(args[5]) ?? 30 : 30

// ---- TCP connection (blocking, simple) ----
func connectTCP() -> Int32 {
    var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                         ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { print("address not found: \(host)"); exit(1) }
    defer { freeaddrinfo(res) }
    let s = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
    guard connect(s, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { print("iPad unreachable (\(host):\(port))"); exit(1) }
    var one: Int32 = 1
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    return s
}
let sock = connectTCP()
let sendQueue = DispatchQueue(label: "sender")
func sendAll(_ d: Data) {
    d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
        var off = 0
        while off < d.count {
            let n = send(sock, p.baseAddress! + off, d.count - off, 0)
            if n <= 0 { print("\nconnexion coupee"); exit(0) }
            off += n
        }
    }
}

// ---- hardware encoder ----
let startCode: [UInt8] = [0, 0, 0, 1]
var frames = 0
var session: VTCompressionSession?
var forceKey = true

func makeEncoder(w: Int, h: Int) {
    VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264,
                               encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                               outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard let s = session else { print("encodeur H.264 indisponible"); exit(1) }
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: Int(mbps * 1_000_000)))
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: Int(mbps * 1_000_000 / 8 * 1.5)), NSNumber(value: 1)] as CFArray)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps))
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
    VTCompressionSessionPrepareToEncodeFrames(s)
}

func output(_ sb: CMSampleBuffer) {
    guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
    var out = Data()
    // key frame: SPS and PPS first
    let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
    let key = !((att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    if key, let fmt = CMSampleBufferGetFormatDescription(sb) {
        for i in 0..<2 {
            var ptr: UnsafePointer<UInt8>?; var len = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                  parameterSetSizeOut: &len, parameterSetCountOut: nil,
                                                                  nalUnitHeaderLengthOut: nil) == noErr, let p = ptr {
                out.append(contentsOf: startCode); out.append(p, count: len)
            }
        }
    }
    // NAL units: 4-byte length -> start code
    var total = 0; var raw: UnsafeMutablePointer<CChar>?
    CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &raw)
    guard let base = raw else { return }
    base.withMemoryRebound(to: UInt8.self, capacity: total) { b in
        var off = 0
        while off + 4 <= total {
            let n = Int(b[off]) << 24 | Int(b[off + 1]) << 16 | Int(b[off + 2]) << 8 | Int(b[off + 3])
            off += 4
            if n <= 0 || off + n > total { break }
            out.append(contentsOf: startCode); out.append(b + off, count: n)
            off += n
        }
    }
    sendQueue.async { sendAll(out) }
    frames += 1
    if frames % fps == 0 { print("\r\(frames) images envoyees", terminator: ""); fflush(stdout) }
}

// ---- screen capture ----
// ScreenCaptureKit sends nothing when the screen does not move: the last frame is then sent again every 0.5 s,
// otherwise the iPad (which hangs up after 4 s without data) would think the sending is over.
let encQueue = DispatchQueue(label: "encodage")
var lastImage: CVPixelBuffer?
var lastSent = Date()
func encode(_ img: CVPixelBuffer) {
    guard let s = session else { return }
    let props: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
    forceKey = false
    lastSent = Date()
    let pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000)
    VTCompressionSessionEncodeFrame(s, imageBuffer: img, presentationTimeStamp: pts,
                                    duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, _, out in
        if status == noErr, let o = out { output(o) }
    }
}
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    var stream: SCStream?
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let img = CMSampleBufferGetImageBuffer(sb) else { return }
        // keep only complete frames (the others mean "nothing changed")
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = att.first?[.status] as? Int, let st = SCFrameStatus(rawValue: raw), st != .complete { return }
        encQueue.async { lastImage = img; encode(img) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { print("\ncapture arretee : \(error.localizedDescription)"); exit(1) }
}

let cap = Capture()
SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, err in
    guard let display = content?.displays.first else {
        print("Screen capture denied: allow this terminal in System Settings > Privacy & Security > Screen Recording")
        exit(1)
    }
    let h = (Int(Double(width) * Double(display.height) / Double(display.width)) / 2) * 2
    makeEncoder(w: width, h: h)
    let cfg = SCStreamConfiguration()
    cfg.width = width; cfg.height = h
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    cfg.showsCursor = true
    cfg.queueDepth = 4
    let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: cap)
    cap.stream = stream
    do { try stream.addStreamOutput(cap, type: .screen, sampleHandlerQueue: DispatchQueue(label: "capture")) }
    catch { print("capture failed: \(error)"); exit(1) }
    stream.startCapture { e in
        if let e = e { print("capture failed: \(e.localizedDescription)"); exit(1) }
        print("Sending the screen (\(width)x\(h), \(fps) fps, \(mbps) Mbit/s) to \(host):\(port)... Ctrl-C to stop.")
    }
}
let idle = DispatchSource.makeTimerSource(queue: encQueue)
idle.schedule(deadline: .now() + 0.5, repeating: 0.5)
idle.setEventHandler { if let img = lastImage, Date().timeIntervalSince(lastSent) >= 0.5 { encode(img) } }
idle.resume()
signal(SIGINT) { _ in print("\narret"); exit(0) }
dispatchMain()
