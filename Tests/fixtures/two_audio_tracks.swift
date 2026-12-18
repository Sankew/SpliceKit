// Write a disposable movie with silent camera audio and a live second track.
import AVFoundation
import Foundation

let mix = AVMutableComposition()
for path in CommandLine.arguments[1...2] {
    let file = AVURLAsset(url: URL(fileURLWithPath: path))
    let source = try await file.loadTracks(withMediaType: .audio)[0]
    let track = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
    try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 44100)),
                              of: source, at: .zero)
}
let url = URL(fileURLWithPath: CommandLine.arguments[3])
let writer = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough)!
writer.outputURL = url
writer.outputFileType = .mov
await writer.export()
guard writer.status == .completed else { fatalError(String(describing: writer.error)) }
let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
precondition(tracks.count == 2)
