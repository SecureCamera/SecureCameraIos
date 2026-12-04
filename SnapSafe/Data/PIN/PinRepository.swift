//
//  PinRepository.swift
//  SnapSafe
//
//  Created by Adam Brown on 9/2/25.
//

import Mockable

@Mockable
protocol PinRepository: Sendable {
    // MARK: - Core PIN APIs

    func setAppPin(_ pin: String) async
    func getHashedPin() async -> HashedPin?

    func hashPin(_ pin: String) async throws -> HashedPin
    func verifyPin(inputPin: String, storedHash: HashedPin) async -> Bool
    func verifyPoisonPillPin(_ pin: String) async -> Bool

    func verifySecurityPin(_ pin: String) async -> Bool
    func hasPoisonPillPin() async -> Bool

    // MARK: - Poison Pill APIs

    func setPoisonPillPin(_ pin: String) async
    func getPlainPoisonPillPin() async -> String?
    func getHashedPoisonPillPin() async -> HashedPin?
    /// Reads what the activation will write, without writing or deleting anything.
    /// Returns `nil` if no pill record is stored. Call this BEFORE deleting any
    /// real data, so a failure here leaves everything intact.
    func preparePoisonPillActivation() async -> PoisonPillActivation?
    /// Makes the prepared pill PIN the active PIN and removes the pill record.
    /// A plain settings write of the prepared record.
    func commitPoisonPillActivation(_ activation: PoisonPillActivation) async
    func removePoisonPillPin() async
}

/// The pill PIN record, encrypted and ready to be written as the active PIN.
struct PoisonPillActivation: Sendable, Equatable {
    let cipheredPin: String
}

let minPinLength = 4
let maxPinLength = 16
