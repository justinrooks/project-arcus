//
//  NotificationSender.swift
//  SkyAware
//
//  Created by Justin Rooks on 1/3/26.
//

import Foundation

protocol NotificationSending: Sendable {
    /// Returns whether the notification request was accepted for scheduling.
    func send(title: String, body: String, subtitle: String, id: String) async -> Bool
    func send(title: String, body: String, subtitle: String, id: String,
              allowsDelivery: @escaping @Sendable () async -> Bool) async -> Bool
}

extension NotificationSending {
    func send(title: String, body: String, subtitle: String, id: String,
              allowsDelivery: @escaping @Sendable () async -> Bool) async -> Bool {
        guard await allowsDelivery(), BackgroundRefreshExecutionContext.permitsCurrentWork else { return false }
        return await send(title: title, body: body, subtitle: subtitle, id: id)
    }
}
