// 1.2.0 leaderboard decoder, verbatim shape from SupabaseService.loadLeaderboard
// (`struct Row: Decodable { let username: String; let score: Int }`), run against
// a real v1 `get_leaderboard` payload after migration 20261210100000.
// The app uses `try?` and silently shows an empty board on failure, so this
// check fails on a decode error AND on an empty result.
//   V1_LEADERBOARD_OUT=/tmp/v1.json deno test ... avatar_ownership.test.ts
//   swift supabase/tests/integration/decoder_compat_1_2_0.swift /tmp/v1.json
import Foundation

struct Row: Decodable { let username: String; let score: Int }

let path = CommandLine.arguments.dropFirst().first ?? "/dev/stdin"
guard let data = FileManager.default.contents(atPath: path) else {
    FileHandle.standardError.write("cannot read \(path)\n".data(using: .utf8)!); exit(2)
}
do {
    let rows = try JSONDecoder().decode([Row].self, from: data)
    guard !rows.isEmpty else { FileHandle.standardError.write("decoded an EMPTY board\n".data(using: .utf8)!); exit(1) }
    for r in rows { print("\(r.username)\t\(r.score)") }
    print("OK: 1.2.0 decoder read \(rows.count) row(s)")
} catch {
    FileHandle.standardError.write("1.2.0 decode FAILED: \(error)\n".data(using: .utf8)!); exit(1)
}
