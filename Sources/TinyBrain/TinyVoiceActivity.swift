import AppKit
import CoreAudio

/// Reads CoreAudio activity flags; never opens a microphone or records audio.
@MainActor enum TinyVoiceActivity {
    static func isRecording() -> Bool {
        let pids = Set(NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "com.aed.whisper" }.map(\.processIdentifier))
        guard !pids.isEmpty else { return false }
        guard #available(macOS 14.2, *) else { return true }
        var address = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyProcessObjectList,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,&size) == noErr else { return true }
        guard size > 0 else { return false }
        var objects = [AudioObjectID](repeating:0,count:Int(size)/MemoryLayout<AudioObjectID>.size)
        let result = objects.withUnsafeMutableBytes { AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,&size,$0.baseAddress!) }
        guard result == noErr else { return true }
        for object in objects {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            address.mSelector = kAudioProcessPropertyPID
            guard AudioObjectGetPropertyData(object,&address,0,nil,&pidSize,&pid) == noErr, pids.contains(pid) else { continue }
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            address.mSelector = kAudioProcessPropertyIsRunningInput
            if AudioObjectGetPropertyData(object,&address,0,nil,&runningSize,&running) != noErr { return true }
            if running != 0 { return true }
        }
        return false
    }
}
