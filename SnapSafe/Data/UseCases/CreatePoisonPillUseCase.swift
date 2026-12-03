//
//  CreatePoisonPillUseCase.swift
//  SnapSafe
//
//  Created by Adam Brown on 9/11/25.
//

import Logging

final class CreatePoisonPillUseCase: @unchecked Sendable {
    private let pinRepository: PinRepository
    private let encryptionScheme: EncryptionScheme
    private let settingsDataSource: SettingsDataSource
    
    init(pinRepository: PinRepository, encryptionScheme: EncryptionScheme, settingsDataSource: SettingsDataSource) {
        self.pinRepository = pinRepository
        self.encryptionScheme = encryptionScheme
        self.settingsDataSource = settingsDataSource
    }
    
    func createPin(pppin: String) async -> Bool {
        await pinRepository.setPoisonPillPin(pppin)
        guard let hashedPPPin = await pinRepository.getHashedPoisonPillPin() else {
            Logger.security.error("Failed to retrieve hashed poison pill pin")
            return false
        }

        do {
            try await encryptionScheme.createKey(plainPin: pppin, hashedPin: hashedPPPin)
        } catch {
            Logger.security.error("Failed to create poison pill key: \(error)")
            return false
        }

        // The poison pill is entered in the same field as the app PIN, so the
        // unlock keyboard must offer letters if this PIN has any.
        await PinKeyboardPolicy.recordPinType(for: pppin, in: settingsDataSource)
        return true
    }
}
