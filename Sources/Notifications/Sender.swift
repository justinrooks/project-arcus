//
//  Sender.swift
//  SkyAware
//
//  Created by Justin Rooks on 10/21/25.
//

import Foundation
import OSLog

struct Sender: NotificationSending {
    private let logger = Logger.notificationsSender
    
    func send(title: String, body: String, subtitle: String, id: String) async -> Bool {
        await send(title: title, body: body, subtitle: subtitle, id: id, allowsDelivery: { true })
    }

    func send(title: String, body: String, subtitle: String, id: String,
              allowsDelivery: @escaping @Sendable () async -> Bool) async -> Bool {
        logger.info("Sending notification")
        let didSchedule = await NotificationManager.shared.notify(title: title, subtitle: subtitle, body: body, id: id,
                                                                  allowsDelivery: allowsDelivery)
        if didSchedule {
            logger.notice("Notification scheduled")
        }
        return didSchedule
    }
}
