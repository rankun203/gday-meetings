import Foundation
import Observation

/// The meeting list's loaded window and paging status, observed apart from MeetingStore.
/// Page fetches during scrolling published through the store and re-evaluated the whole
/// window. Only the meeting list column and its count read the window; the root reads
/// `isEmpty`, which changes only when the window becomes empty or nonempty.
@MainActor @Observable
final class MeetingListState {
    var catalog: [MeetingListEntry] = [] {
        didSet {
            if isEmpty != catalog.isEmpty { isEmpty = catalog.isEmpty }
        }
    }
    private(set) var isEmpty = true
    var visibleIDs: [UUID] = []
    var isLoading = false
    var isSearching = false
    var error: String?
    var hasMore = true
    var hasPrevious = false
}

/// Existing paging code reads and writes the list window through these forwards.
/// Reads in view bodies are tracked by Observation on `meetingList`, not by the store.
extension MeetingStore {
    var meetingCatalog: [MeetingListEntry] {
        get { meetingList.catalog }
        set { meetingList.catalog = newValue }
    }
    var visibleMeetingIDs: [UUID] {
        get { meetingList.visibleIDs }
        set { meetingList.visibleIDs = newValue }
    }
    var isLoadingMeetingPage: Bool {
        get { meetingList.isLoading }
        set { if meetingList.isLoading != newValue { meetingList.isLoading = newValue } }
    }
    var isSearchingMeetings: Bool {
        get { meetingList.isSearching }
        set { if meetingList.isSearching != newValue { meetingList.isSearching = newValue } }
    }
    var meetingPageError: String? {
        get { meetingList.error }
        set { if meetingList.error != newValue { meetingList.error = newValue } }
    }
    var meetingPageHasMore: Bool {
        get { meetingList.hasMore }
        set { if meetingList.hasMore != newValue { meetingList.hasMore = newValue } }
    }
    var meetingPageHasPrevious: Bool {
        get { meetingList.hasPrevious }
        set { if meetingList.hasPrevious != newValue { meetingList.hasPrevious = newValue } }
    }
}
