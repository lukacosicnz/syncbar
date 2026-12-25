import SyncCore

/// Live numbers are only worth the effort while someone can see them. The panel and the windows both show some, so
/// neither can decide alone.
final class Audience {
    enum Place { case panel, windows }

    private let service: any SyncService
    private var places: Set<Place> = []

    init(service: any SyncService) { self.service = service }

    func set(_ place: Place, isWatching: Bool) {
        let before = places.isEmpty
        if isWatching { places.insert(place) } else { places.remove(place) }
        guard places.isEmpty != before else { return }
        // Reads the latest state when it runs, so quick changes can't leave the wrong one behind.
        Task { await service.setAttentive(!places.isEmpty) }
    }
}
