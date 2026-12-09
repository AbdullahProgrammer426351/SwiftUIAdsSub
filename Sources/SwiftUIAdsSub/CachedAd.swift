import Foundation

enum AdCacheLifetime {
    static let appOpen: Duration = .seconds(4 * 60 * 60)
    static let standard: Duration = .seconds(60 * 60)
}

struct CachedAd<Creative> {
    let creative: Creative
    let loadedAt: ContinuousClock.Instant

    init(_ creative: Creative, loadedAt: ContinuousClock.Instant = ContinuousClock.now) {
        self.creative = creative
        self.loadedAt = loadedAt
    }

    var age: TimeInterval { loadedAt.duration(to: .now).adSeconds }

    func isExpired(after lifetime: Duration, now: ContinuousClock.Instant = ContinuousClock.now) -> Bool {
        now >= loadedAt.advanced(by: lifetime)
    }
}

enum AdCacheStatus { case missing, fresh, expired }

func cacheStatus<T>(_ cache: CachedAd<T>?, lifetime: Duration) -> AdCacheStatus {
    guard let cache else { return .missing }
    return cache.isExpired(after: lifetime) ? .expired : .fresh
}
