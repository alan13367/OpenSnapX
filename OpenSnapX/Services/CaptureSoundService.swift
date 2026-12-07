import AppKit

@MainActor
protocol CaptureSoundPlaying: AnyObject {
    func playCaptureSound()
}

@MainActor
final class SystemCaptureSoundPlayer: CaptureSoundPlaying {
    /// Loaded by the first capture, not at launch.
    private lazy var sound: NSSound? = {
        let shutterPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Shutter.aif"
        let sound = NSSound(contentsOfFile: shutterPath, byReference: true)
            ?? NSSound(named: NSSound.Name("Tink"))
        sound?.volume = 0.16
        return sound
    }()

    func playCaptureSound() {
        guard let sound else { return }
        sound.stop()
        sound.currentTime = 0
        sound.play()
    }
}
