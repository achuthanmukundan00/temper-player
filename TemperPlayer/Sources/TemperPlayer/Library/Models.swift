import Foundation

struct Track: Identifiable, Codable, Equatable {
  let id: String  // SHA-256 of absolute path
  var path: String
  var title: String?
  var artist: String?
  var album: String?
  var albumArtist: String?
  var trackNo: Int?
  var discNo: Int?
  var year: Int?
  var genre: String?
  var duration: Double
  var format: String
  var sampleRate: Int
  var bitDepth: Int
  var channels: Int
  var bitrate: Int
  var fileSize: Int
  var dateAdded: Date
  var lastPlayed: Date?
  var playCount: Int
  var artworkPath: String?
  var dcOffset: Double?
  var lufs: Double?
  var truePeak: Double?
  var dynamicRange: Double?
  var phaseCorrelation: Double?
  var loudnessRange: Double?
  /// Which `Analysis.version` measured the track, or 0.
  var analysisVersion = 0

  var displayTitle: String {
    if let title, !title.isEmpty { return title }
    return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
  }
}

struct Playlist: Identifiable, Codable {
  let id: String
  var name: String
  var description: String?
  var created: Date
  var modified: Date
  var tracks: [String]  // track IDs in order
}
