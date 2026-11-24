// Exits 0 only if the file is a playable movie: it opens, has a video track and a
// positive duration. Used by record-flows.sh, since a recorder that dies mid-way can
// leave a non-empty but unreadable file.
//
//   swift scripts/check-movie.swift movie.mp4
import AVFoundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: check-movie.swift MOVIE\n".data(using: .utf8)!)
    exit(2)
}
let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
do {
    let (duration, videoTracks, playable) = try await (asset.load(.duration), asset.loadTracks(withMediaType: .video), asset.load(.isPlayable))
    guard playable, !videoTracks.isEmpty, duration.seconds > 0 else {
        FileHandle.standardError.write("not a playable movie (duration \(duration.seconds)s, \(videoTracks.count) video tracks)\n".data(using: .utf8)!)
        exit(1)
    }
    print(String(format: "%.1fs", duration.seconds))
} catch {
    FileHandle.standardError.write("cannot open movie: \(error.localizedDescription)\n".data(using: .utf8)!)
    exit(1)
}
