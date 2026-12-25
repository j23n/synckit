import Foundation

/// A device of the vault, for the app's list of devices.
public struct SyncDevice: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    /// What the device said it is, such as `mac`, `iphone` or `ipad`.
    public let kind: String
    public let isThisDevice: Bool
    public let addedAt: Date
    /// When it last said how far it had read; for this device, when it last
    /// synced.
    public let lastSynced: Date?

    init(_ entry: Keyring.Device, _ details: Keyring.Details?, isThisDevice: Bool, lastSynced: Date? = nil) {
        (id, name, kind, addedAt) = (entry.id, details?.name ?? "", details?.kind ?? "", entry.addedAt)
        (self.isThisDevice, self.lastSynced) = (isThisDevice, lastSynced)
    }

    /// One that isn't in any vault, for previews, tests and pictures.
    public init(id: String, name: String, kind: String, isThisDevice: Bool, addedAt: Date, lastSynced: Date?) {
        (self.id, self.name, self.kind, self.addedAt) = (id, name, kind, addedAt)
        (self.isThisDevice, self.lastSynced) = (isThisDevice, lastSynced)
    }
}

/// A new device's request, already proven to come from whoever has the code.
public struct JoinRequest: Sendable, Equatable {
    public let name: String
    public let kind: String
    /// Six digits both devices show, for the person to compare.
    public let confirmation: String
    let device: Keyring.Device
    /// The request's bytes as they were read, to check they didn't change
    /// before the person approved it.
    let bytes: Data
}

/// How far a new device got with joining.
public enum JoinProgress: Sendable, Equatable {
    /// Waiting for the other device.
    case waiting
    /// Show this number. Once the person says that the other device shows it
    /// too, call ``SyncEngine/confirmJoining(with:)``.
    case confirm(String)
    /// The person confirmed the number here, but hasn't approved this device
    /// on the other one yet.
    case waitingForApproval
    /// The person didn't approve this device on the other one, such as because
    /// the numbers differ. This device has stopped joining, and nothing on it
    /// has changed.
    case refused
    /// This device is in the vault. Sync to get everything.
    case joined
}

/// What one sync did.
public struct SyncReport: Sendable, Equatable {
    /// How many objects went up.
    public var uploaded = 0
    public var appliedLogs = 0
    /// Entities that other devices changed or deleted: work the app's own
    /// files or tables out again from them, then call
    /// ``SyncEngine/handled(_:)``. Until then every report has them again, so
    /// none are missed when a sync fails halfway or the app stops.
    public var changed: Set<EntityID> = []
    /// Entities that came back, because they were deleted on one device and
    /// edited on another that didn't know. Also in `changed`.
    /// ``SyncEngine/revival(of:)`` says which devices those were.
    public var revived: Set<EntityID> = []
    /// Entities that several devices together made too big, so that this
    /// device left something out. Others may have left out something else.
    /// They stay here until they're deleted. Ask the person to split what they
    /// hold, and to delete them on each device. What was added on another
    /// device may only be there. One with a natural key can't be used again.
    public var tooLarge: Set<EntityID> = []
    /// Objects that couldn't be opened, weren't signed by a device that
    /// counts, or build on something that isn't there. They aren't applied,
    /// and stop that device's log. One that stays here is worth telling the
    /// person about: something in the store is damaged or missing.
    public var rejected: Set<String> = []
    /// Objects that the store lists but couldn't hand over. They hold up only
    /// what the same device wrote after them, and are tried again.
    public var unavailable: Set<String> = []
    /// Devices that wrote more than this one can read yet, also removed ones
    /// whose last edits only the device that removed them had. Normal for a
    /// moment. After a day this device asks the others for what it misses, so
    /// one that stays here for days is worth telling the person about.
    public var behind: Set<String> = []
    /// The store holds objects written under a keyring version it doesn't
    /// show. This device sends nothing until it does. Normal for a moment
    /// after another device was added or removed.
    public var isWaitingForKeyring: Bool { isWaiting || !waitingFor.isEmpty }
    /// The devices that wrote those objects. If it's always the same one,
    /// something may be wrong with it: removing it ends the wait. If there are
    /// several, remove one after the other.
    public package(set) var waitingFor: Set<String> = []
    var isWaiting = false
    /// Whether another device wrote something that only a newer version of the
    /// app can read. Ask the person to update it. Nothing is lost meanwhile.
    public package(set) var needsNewerApp = false
    /// The last of the changes in this report.
    var lastChange = 0
    /// The keyring doesn't have this device: another change made at the same
    /// moment as the one that added it won. The device that added it adds it
    /// again when it syncs. If that one was removed or lost, only adding this
    /// device again helps.
    public var isLeftOut = false
    /// Two devices removed each other. This device stays with the list of
    /// devices it follows and goes on, but others may follow another one.
    /// Show the list. If ``heldFor`` names both, removing the lost one here
    /// settles it. Otherwise ``SyncEngine/recover(with:keeping:keepingEdits:side:acceptingLosses:)``
    /// on a device that the person still has does. Also when the recovery
    /// code was changed on two devices at once: then add the devices with the
    /// one code again from a device with the other, remove their old IDs, and
    /// call ``SyncEngine/giveUpOtherSides()``. It's also true on a device
    /// whose own changes to the list the others ignore, because one that isn't
    /// in the vault any more removed it, and on one that can't read what one
    /// of two devices that removed each other writes, because that one removed
    /// it too. Until it's settled, nothing is deleted from the store.
    public var isKeyringDisputed = false
    /// Devices that someone removed and that are in the vault all the same:
    /// the one that removed them was itself removed, devices removed each
    /// other, or a change of the recovery code crossed it. This device sends
    /// no edits meanwhile, because they could read them. Ask the person about
    /// each, then call ``SyncEngine/remove(_:)`` or ``SyncEngine/trust(_:)``.
    /// Other devices may ask as well.
    public var heldFor: Set<String> = []
    /// Another device changed the recovery code: one saved here is void.
    public var recoveryCodeChanged = false
    /// Devices whose newest read marker is more than 14 days old. They hold
    /// up erasing: after 90 days, offer to remove them.
    public var quietDevices: Set<String> = []
    /// Another vault for this app, found within a day of setting this one up:
    /// ask whether another of the person's devices is setting up sync too.
    public var otherVault: OtherVault?

    public init() {}
}

/// Why an entity is there although someone deleted it. ``SyncEngine/writer(_:)``
/// has the devices' names.
public struct Revival: Sendable, Equatable {
    /// The device it was deleted on last.
    public let deletedOn: String
    public let deletedAt: Date
    /// The device that made the last edit the deletion didn't know of.
    public let editedOn: String
    public let editedAt: Date

    package init(deletedOn: String, deletedAt: Date, editedOn: String, editedAt: Date) {
        (self.deletedOn, self.deletedAt, self.editedOn, self.editedAt) = (deletedOn, deletedAt, editedOn, editedAt)
    }
}

/// One side of a vault whose devices removed each other.
public struct KeyringSide: Identifiable, Sendable, Equatable {
    public let id: String
    /// When its list of devices last changed.
    public let changedAt: Date
    public let devices: [SyncDevice]
    /// The devices that every side has. Only these can be kept when there are
    /// several sides: a stolen device may have added others to its own, with
    /// any name.
    public let onEverySide: Set<String>

    package init(id: String, changedAt: Date, devices: [SyncDevice], onEverySide: Set<String>) {
        (self.id, self.changedAt, self.devices, self.onEverySide) = (id, changedAt, devices, onEverySide)
    }
}

/// Another vault for the same app, found soon after this device set one up.
public struct OtherVault: Sendable, Equatable {
    public let vault: String
    /// Whether this device should give up its own vault for that one, once
    /// the person says another of their devices set it up: the other's
    /// version 1 has the lower ID. It then joins with
    /// ``SyncEngine/requestToJoin(with:keepingEdits:)``.
    public let wins: Bool

    package init(vault: String, wins: Bool) { (self.vault, self.wins) = (vault, wins) }
}
