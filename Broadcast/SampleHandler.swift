import CoreMedia
import Foundation
import ReplayKit

/// ReplayKit 屏幕广播上传扩展（复用共享 CastBroadcastEngine 向车机 192.168.0.1 推送 H.264 画面）
final class SampleHandler: RPBroadcastSampleHandler {
    private let engine = CastBroadcastEngine()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        engine.start { [weak self] message in
            self?.finishBroadcastWithError(NSError(
                domain: "com.zeeholite.cast",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            ))
        }
    }

    override func broadcastPaused() {
        engine.pause()
    }

    override func broadcastResumed() {
        engine.resume()
    }

    override func broadcastFinished() {
        engine.stop()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        if sampleBufferType == .video {
            engine.handleVideoSample(sampleBuffer)
        }
    }
}
