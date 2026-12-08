//
//  Created by Maurice Parker on 9/13/19.
//

import Foundation
import OSLog

public extension Notification.Name {
	/// Posted on the main actor when a file has failed to save several times in a row. Posted once per run of failures.
	static let ManagedResourceFileRepeatedlyFailedToSave = Notification.Name(rawValue: "ManagedResourceFileRepeatedlyFailedToSave")
}

open class ManagedResourceFile: NSObject, NSFilePresenter, @unchecked Sendable {

	public struct UserInfoKeys {
		/// The underlying error, if one was reported. Not present when the file data couldn't be produced.
		public static let error = "error"
	}

	/// The number of consecutive failed saves before ManagedResourceFileRepeatedlyFailedToSave is posted.
	private static let failureNotificationThreshold = 3

	private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "VinUtility")
	private let fileURL: URL
	private let operationQueue: OperationQueue

	private let _isDirty = OSAllocatedUnfairLock<Bool>(initialState: false)
	private var isDirty: Bool {
		get {
			_isDirty.withLock { $0 }
		}
		set {
			_isDirty.withLock { $0 = newValue }
		}
	}

	private let _lastModificationDate = OSAllocatedUnfairLock<Date?>(initialState: nil)
	private var lastModificationDate: Date? {
		get {
			_lastModificationDate.withLock { $0 }
		}
		set {
			_lastModificationDate.withLock { $0 = newValue }
		}
	}

	private let _isDeleted = OSAllocatedUnfairLock<Bool>(initialState: false)
	private var isDeleted: Bool {
		get {
			_isDeleted.withLock { $0 }
		}
		set {
			_isDeleted.withLock { $0 = newValue }
		}
	}

	private let consecutiveSaveFailures = OSAllocatedUnfairLock<Int>(initialState: 0)

	private var saveLock = OSAllocatedUnfairLock()
	private var saveWorkItem: DispatchWorkItem?

	public var presentedItemURL: URL? {
		return fileURL
	}
	
	public var presentedItemOperationQueue: OperationQueue {
		return operationQueue
	}
	
	public init(fileURL: URL) {
		
		self.fileURL = fileURL
		
		operationQueue = OperationQueue()
		operationQueue.qualityOfService = .userInteractive
		operationQueue.maxConcurrentOperationCount = 1
	
		super.init()
		
		NSFileCoordinator.addFilePresenter(self)
	}
	
	public func presentedItemDidChange() {
		guard !isDirty else { return }
		Task { @MainActor in
			self.load()
		}
	}
	
	public func savePresentedItemChanges(completionHandler: @escaping @Sendable (Error?) -> Void) {
		Task {
			await saveIfNecessary()
			completionHandler(nil)
		}
	}
	
	public func relinquishPresentedItem(toReader reader: @escaping @Sendable (( @Sendable() -> Void)?) -> Void) {
		performWorkItem()
		reader() {}
	}
	
	public func relinquishPresentedItem(toWriter writer: @escaping @Sendable (( @Sendable () -> Void)?) -> Void) {
		performWorkItem()
		writer() {}
	}
	
	public func markAsDirty() {
		// A deleted file that gets changed again, like when undoing the change that emptied it, needs saving again.
		let wasDeleted = _isDeleted.withLock {
			let wasDeleted = $0
			$0 = false
			return wasDeleted
		}
		if wasDeleted {
			resume()
		}

		isDirty = true
		debounceSaveToDisk()
	}
	
	@MainActor
	public func load() {
		guard !isDirty else { return }
		loadFile()
	}
	
	public func saveIfNecessary() async {
		guard isDirty, !isDeleted else { return }

		// Clear the flag before saving so that changes made while the save is in progress mark the file dirty again.
		isDirty = false

		switch await saveFile() {
		case .success:
			consecutiveSaveFailures.withLock { $0 = 0 }
		case .failure(let error):
			guard !isDeleted else { return }

			// The changes only exist in memory. Mark the file dirty again so that they get retried.
			markAsDirty()

			let failureCount = consecutiveSaveFailures.withLock {
				$0 += 1
				return $0
			}

			if failureCount == Self.failureNotificationThreshold {
				postRepeatedlyFailedToSave(error: error)
			}
		}
	}

	public func delete() {
		suspend()
		isDeleted = true
		deleteFile()
	}

	public func resume() {
		NSFileCoordinator.addFilePresenter(self)
	}
	
	public func suspend() {
		performWorkItem()
		NSFileCoordinator.removeFilePresenter(self)
	}
	
	@MainActor
	open func fileDidLoad(data: Data) {
		fatalError("Function not implemented")
	}
	
	@MainActor
	open func fileWillSave() async -> Data? {
		fatalError("Function not implemented")
	}

}

// MARK: Helpers

private extension ManagedResourceFile {

	enum SaveResult {
		case success
		/// The underlying error, if there was one.
		case failure(NSError?)
	}

	func debounceSaveToDisk() {
		saveLock.lock()
		defer { saveLock.unlock() }
		
		saveWorkItem?.cancel()
		saveWorkItem = DispatchWorkItem { [weak self] in
			guard let self = self else { return }
			Task {
				await self.saveIfNecessary()
			}
		}
		
		DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5.0, execute: saveWorkItem!)
	}
	
	func performWorkItem() {
		saveLock.lock()
		defer { saveLock.unlock() }

		saveWorkItem?.perform()
		saveWorkItem = nil
	}
	
	@MainActor
	func loadFile() {
		var fileData: Data? = nil
		let errorPointer: NSErrorPointer = nil
		let fileCoordinator = NSFileCoordinator(filePresenter: self)
		
		fileCoordinator.coordinate(readingItemAt: fileURL, options: [], error: errorPointer, byAccessor: { readURL in
			do {
				let resourceValues = try readURL.resourceValues(forKeys: [.contentModificationDateKey])
				if lastModificationDate != resourceValues.contentModificationDate {
					lastModificationDate = resourceValues.contentModificationDate
					fileData = try Data(contentsOf: readURL)
				}
			} catch {
				logger.error("Account read from disk failed: \(error.localizedDescription, privacy: .public)")
			}
		})
		
		if let error = errorPointer?.pointee {
			logger.error("Account read from disk coordination failed: \(error.localizedDescription, privacy: .public)")
		}

		guard let fileData else { return }
		
		fileDidLoad(data: fileData)
	}
	
	/// Succeeds if the file was written to disk. A failure carries the underlying error, if there was one.
	func saveFile() async -> SaveResult {
		guard let fileData = await fileWillSave() else {
			logger.error("Save to disk failed: unable to produce file data")
			return .failure(nil)
		}

		var writeError: NSError?
		var coordinationError: NSError?
		var didWrite = false
		let fileCoordinator = NSFileCoordinator(filePresenter: self)

		fileCoordinator.coordinate(writingItemAt: fileURL, options: [], error: &coordinationError, byAccessor: { writeURL in
			do {
				// Write to a temporary file and swap it in, so a crash or power loss mid-write can't leave a cut-short file.
				try fileData.write(to: writeURL, options: .atomic)
				didWrite = true
				let resourceValues = try writeURL.resourceValues(forKeys: [.contentModificationDateKey])
				lastModificationDate = resourceValues.contentModificationDate
			} catch let error as NSError {
				if !didWrite {
					writeError = error
				}
				logger.error("Save to disk failed: \(error.localizedDescription, privacy: .public)")
			}
		})

		if let coordinationError {
			logger.error("Save to disk coordination failed: \(coordinationError.localizedDescription, privacy: .public)")
		}

		return didWrite ? .success : .failure(writeError ?? coordinationError)
	}

	func postRepeatedlyFailedToSave(error: NSError?) {
		Task { @MainActor in
			var userInfo = [AnyHashable: Any]()
			userInfo[Self.UserInfoKeys.error] = error
			NotificationCenter.default.post(name: .ManagedResourceFileRepeatedlyFailedToSave, object: self, userInfo: userInfo)
		}
	}
	
	func deleteFile() {
		let errorPointer: NSErrorPointer = nil
		let fileCoordinator = NSFileCoordinator(filePresenter: self)
		
		fileCoordinator.coordinate(writingItemAt: fileURL, options: [.forDeleting], error: errorPointer, byAccessor: { writeURL in
			do {
				if FileManager.default.fileExists(atPath: writeURL.path) {
					try FileManager.default.removeItem(atPath: writeURL.path)
				}
			} catch let error as NSError {
				logger.error("Delete from disk failed: \(error.localizedDescription, privacy: .public)")
			}
		})
		
		if let error = errorPointer?.pointee {
			logger.error("Delete from disk coordination failed: \(error.localizedDescription, privacy: .public)")
		}
	}

}
