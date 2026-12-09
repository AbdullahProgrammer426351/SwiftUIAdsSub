//
//  AdsId.swift
//  Ads&Susbcription
//
//  Created by MacBook on 12/07/2025.
//

import Foundation


import Foundation
import Combine

@MainActor
class AdsId : ObservableObject{
    static let shared = AdsId()
    @Published var BANNER_ID: String = ""
    @Published var NATIVE_ID: String = ""
    @Published var INTERSTITIAL_ID: String = ""
    @Published var FREQUENCY_INTERSTITIAL_ID: String = ""
    @Published var FREQUENCY_APP_OPEN_ID: String = ""
    @Published var APP_OPEN_ID: String = ""
    @Published var REWARDED_ID: String = ""
    @Published var YANDEX_BANNER_ID: String = ""
    @Published var YANDEX_NATIVE_ID: String = ""
    @Published var YANDEX_INTERSTITIAL_ID: String = ""
    @Published var YANDEX_FREQUENCY_INTERSTITIAL_ID: String = ""
    @Published var YANDEX_APP_OPEN_ID: String = ""
    @Published var YANDEX_FREQUENCY_APP_OPEN_ID: String = ""
    @Published var YANDEX_REWARDED_ID: String = ""
}
