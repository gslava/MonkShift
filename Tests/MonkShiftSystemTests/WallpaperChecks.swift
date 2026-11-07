import Foundation

@MainActor enum WallpaperChecks {
    static func testDelayedConfirmation() async throws {
        var published = false
        var waits = 0
        try await WallpaperService.confirm({ published }, error: "Not published", wait: {
            waits += 1
            await Task.yield()
            published = true
        })
        try require(waits == 1, "A delayed wallpaper update was rejected or confirmation kept waiting after success")

        try await WallpaperService.confirm({ true }, error: "Already published", wait: {
            throw CheckFailure(description: "An already confirmed wallpaper should not wait")
        })
    }

    static func testUnconfirmedChangeFails() async throws {
        var waits = 0
        do {
            try await WallpaperService.confirm({ false }, error: "Wallpaper was not retained", wait: { waits += 1 })
        } catch {
            try require(error.localizedDescription == "Wallpaper was not retained", "Wallpaper failure lost its explanation")
            try require(waits == 20, "Wallpaper confirmation did not stop after its bounded retries")
            return
        }
        throw CheckFailure(description: "An unconfirmed wallpaper change was reported as success")
    }

    static func testCancellationIsPreserved() async throws {
        do {
            try await WallpaperService.confirm({ false }, error: "Not published", wait: { throw CancellationError() })
        } catch is CancellationError { return }
        throw CheckFailure(description: "Wallpaper confirmation did not preserve cancellation")
    }
}
