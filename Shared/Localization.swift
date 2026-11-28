//
//  Localization.swift
//  Kuruş / Cent — Dil, marka adı ve yerel para biçimi
//
//  Hedefler: App + Widget Extension
//
//  • Cihaz dili Türkçe ise marka "Kuruş", diğer tüm dillerde "Cent".
//  • Para birimi ve ayırıcılar `Locale.current`'tan gelir: tr_TR → ₺1.250,50 · en_US → $1,250.50
//    · de_DE → 1.250,50 € · en_GB → £1,250.50. Sembolün önde/arkada olması da yereldir.
//

import Foundation

// MARK: - Dil ve marka

enum AppLanguage {
    /// Uygulamanın desteklediği arayüz dilleri. Katalogda olmayan diller İngilizce açılır.
    enum Code: String, Sendable {
        case tr, en, nb, sv, da, de
    }

    /// Uygulamanın görüntülediği dil (Bundle'ın seçtiği yerelleştirme; "no"/"nn" → nb).
    static var code: Code {
        let id = Bundle.main.preferredLocalizations.first
            ?? Locale.current.language.languageCode?.identifier ?? "en"
        let base = String(id.prefix { $0 != "-" && $0 != "_" })
        switch base {
        case "no", "nn": return .nb
        default: return Code(rawValue: base) ?? .en
        }
    }

    /// Uygulamanın görüntülediği dil Türkçe mi?
    static var isTurkish: Bool { code == .tr }

    /// Uygulama içi marka adı: "Kuruş" (tr) / "Cent" (diğer diller)
    static var brandName: String { isTurkish ? "Kuruş" : "Cent" }

    /// Dosya adları için ASCII marka: "Kurus" / "Cent"
    static var brandSlug: String { isTurkish ? "Kurus" : "Cent" }
}

// MARK: - Para birimi

enum Money {
    /// Cihaz bölgesinin para birimi (TR → TRY, US → USD, DE → EUR, NO → NOK, SE → SEK, DK → DKK).
    /// `Expense.currencyCode == nil` olan kayıtlar bu para birimindedir.
    static var homeCurrency: String {
        Locale.current.currency?.identifier ?? (AppLanguage.isTurkish ? "TRY" : "USD")
    }

    /// "kr" üç ülkede ortak: bölge NOK/SEK/DKK ise o, değilse dile göre (sv → SEK, da → DKK, diğer → NOK).
    static var kroneCode: String {
        let home = homeCurrency
        if ["NOK", "SEK", "DKK"].contains(home) { return home }
        switch AppLanguage.code {
        case .sv: return "SEK"
        case .da: return "DKK"
        default: return "NOK"
        }
    }

    /// Ayrıştırıcının tanıdığı sembol/kod/kelime → ISO kod.
    static let symbols: [String: String] = ["₺": "TRY", "$": "USD", "€": "EUR", "£": "GBP"]
    static var codes: [String: String] {
        [
            "try": "TRY", "tl": "TRY", "usd": "USD", "eur": "EUR", "gbp": "GBP",
            "nok": "NOK", "sek": "SEK", "dkk": "DKK", "chf": "CHF", "kr": kroneCode,
        ]
    }
    /// Yalnızca tutarın ARDINDAN gelince para birimi sayılır ("Kahve 5 dolar"); önde gelen
    /// "Dolar 1000" döviz alımı (Birikim) olarak kalır.
    static var trailingWords: [String: String] {
        [
            "lira": "TRY", "dolar": "USD", "dollar": "USD", "dollars": "USD", "bucks": "USD",
            "euro": "EUR", "euros": "EUR", "avro": "EUR", "pound": "GBP", "pounds": "GBP", "sterlin": "GBP",
            "krone": kroneCode, "kroner": kroneCode, "krona": "SEK", "kronor": "SEK", "kronen": kroneCode,
        ]
    }
}

// MARK: - Yerel para biçimi

enum CurrencyFormat {

    struct Style: Sendable {
        let symbol: String
        let symbolFirst: Bool
        let spacing: String
        let grouping: String
        let decimal: String
    }

    /// `NumberFormatter` her çizimde yeniden kurulmasın diye (yerel ayar + para birimi) başına önbellek.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var styles: [String: Style] = [:]

        func style(for key: String, make: () -> Style) -> Style {
            lock.lock()
            defer { lock.unlock() }
            if let cached = styles[key] { return cached }
            let made = make()
            styles[key] = made
            return made
        }
    }

    private static let cache = Cache()

    static func style(for currency: String? = nil) -> Style {
        let code = currency ?? Money.homeCurrency
        let locale = Locale.current
        return cache.style(for: "\(locale.identifier)|\(code)") {
            let f = NumberFormatter()
            f.locale = locale
            f.numberStyle = .currency
            f.currencyCode = code
            let symbol = f.currencySymbol ?? code
            let pattern = (f.positiveFormat ?? "¤#,##0.00").trimmingCharacters(in: .whitespaces)
            let symbolFirst = pattern.hasPrefix("¤")
            let spacedPattern = pattern.contains("¤ ") || pattern.contains(" ¤")
                || pattern.contains("¤\u{00A0}") || pattern.contains("\u{00A0}¤")
            // "TRY1,250.00" gibi harfli sembollerde boşluk şart.
            let needsSpace = spacedPattern || symbol.contains(where: \.isLetter)
            return Style(
                symbol: symbol,
                symbolFirst: symbolFirst,
                spacing: needsSpace ? "\u{00A0}" : "",
                grouping: f.currencyGroupingSeparator ?? locale.groupingSeparator ?? ",",
                decimal: f.currencyDecimalSeparator ?? locale.decimalSeparator ?? "."
            )
        }
    }

    /// Tutar parçaları: işaret, gruplanmış tam kısım, iki haneli kuruş/cent ve yerel stil.
    static func parts(_ value: Decimal, currency: String? = nil) -> (sign: String, integer: String, fraction: String, style: Style) {
        let style = style(for: currency)
        let rounded = value.rounded(2)
        let negative = rounded < 0
        let absolute = negative ? -rounded : rounded
        let cents = NSDecimalNumber(decimal: absolute * 100).int64Value
        return (
            negative ? "−" : "",
            grouped(cents / 100, separator: style.grouping),
            String(format: "%02lld", cents % 100),
            style
        )
    }

    static func grouped(_ value: Int64, separator: String) -> String {
        let digits = String(value)
        var out = ""
        for (index, char) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(separator) }
            out.append(char)
        }
        return out
    }

    /// "₺12.000,50" · "$12,000.50" · "12.000,50 €" — `fraction: false` ile yuvarlanmış tam sayı.
    static func string(_ value: Decimal, fraction: Bool = true, currency: String? = nil) -> String {
        let p = parts(fraction ? value : value.rounded(0), currency: currency)
        let s = p.style
        let number = p.integer + (fraction ? s.decimal + p.fraction : "")
        return s.symbolFirst
            ? "\(p.sign)\(s.symbol)\(s.spacing)\(number)"
            : "\(p.sign)\(number)\(s.spacing)\(s.symbol)"
    }

    /// CSV için: gruplamasız, yerel ondalık ayırıcı ("642,50" / "642.50").
    static func plain(_ value: Decimal) -> String {
        let p = parts(value)
        return "\(p.sign.isEmpty ? "" : "-")\(p.integer.replacingOccurrences(of: p.style.grouping, with: ""))\(p.style.decimal)\(p.fraction)"
    }
}

// MARK: - Dile göre örnekler (açılış demosu, widget çipleri, giriş ipucu)

struct QuickSample: Identifiable, Sendable {
    let id: String
    let title: String
    let amount: Decimal
    let category: ExpenseCategory

    /// Ayrıştırıcıya giden komut: "Kahve 145", "S&P 500 500"
    var command: String { "\(title) \(NSDecimalNumber(decimal: amount).stringValue)" }
}

enum QuickSamples {
    private static func q(_ id: String, _ title: String, _ amount: Decimal, _ category: ExpenseCategory) -> QuickSample {
        QuickSample(id: id, title: title, amount: amount, category: category)
    }

    /// Widget çipleri — dile göre yerel market ve yerel tutarlar
    static var all: [QuickSample] {
        switch AppLanguage.code {
        case .tr: [q("coffee", "Kahve", 145, .coffee), q("market", "Migros", 640, .market), q("savings", "Altın", 4500, .savings)]
        case .nb: [q("coffee", "Kaffe", 45, .coffee), q("market", "Kiwi", 350, .market), q("savings", "Fond", 1000, .savings)]
        case .sv: [q("coffee", "Kaffe", 45, .coffee), q("market", "ICA", 350, .market), q("savings", "Fonder", 1000, .savings)]
        case .da: [q("coffee", "Kaffe", 40, .coffee), q("market", "Netto", 300, .market), q("savings", "Aktier", 1000, .savings)]
        case .de: [q("coffee", "Kaffee", 4, .coffee), q("market", "REWE", 45, .market), q("savings", "ETF", 100, .savings)]
        case .en: [q("coffee", "Coffee", 5, .coffee), q("market", "Whole Foods", 85, .market), q("savings", "S&P 500", 500, .savings)]
        }
    }

    /// İlk açılış demosu — "Aha!" anı: marka, kart, abonelik, taksit ve birikim dört girişte.
    /// (Widget çipleri `all` listesini kullanır; demo ondan bağımsızdır.)
    /// 1) Günlük harcama + marka  2) Karta bağlı abonelik  3) Kartla taksitli alışveriş  4) Birikim
    /// Kart adı her zaman tutardan sonra yazılır ("Netflix 15 Chase").
    static var demoCommands: [String] {
        switch AppLanguage.code {
        case .tr: ["Migros 850", "Netflix 109 Yapı Kredi", "Apple 6000 3 taksit Yapı Kredi", "Altın 2000"]
        case .nb: ["Kiwi 450", "Netflix 149 DNB", "Apple 12000 3x DNB", "Fond 1000"]
        case .sv: ["ICA 450", "Netflix 149 Swedbank", "Apple 12000 3x Swedbank", "Fonder 1000"]
        case .da: ["Netto 350", "Netflix 129 Danske Bank", "Apple 9000 3x Danske Bank", "Aktier 1000"]
        case .de: ["REWE 45", "Netflix 13 Sparkasse", "Apple 1200 3x Sparkasse", "ETF 100"]
        case .en: ["Whole Foods 85", "Netflix 15 Chase", "Apple 600 3x Chase", "S&P 500 500"]
        }
    }

    /// Giriş çubuğu ipucu (ilk görünen)
    static var placeholder: String { hints[0] }

    /// Giriş kutusu boşken birkaç saniyede bir dönen örnek komutlar (Heuristic #10).
    /// Yalnızca ayrıştırıcının gerçekten anladığı komutlar: tutar, marka, taksit, gelir, "dün".
    static var hints: [String] {
        switch AppLanguage.code {
        case .tr: ["Kahve 85 TL", "Netflix 109", "Market 450 dün", "Telefon 36000 3t", "+Maaş 65000", "Kira 25000"]
        case .nb: ["Kaffe 45 kr", "Spotify 129", "Lunsj 150 i går", "Telefon 9000 3x", "+Lønn 45000", "Husleie 12000"]
        case .sv: ["Kaffe 45 kr", "Spotify 129", "Lunch 120 igår", "Telefon 9000 3x", "+Lön 35000", "Hyra 9000"]
        case .da: ["Kaffe 40 kr", "Spotify 109", "Frokost 95 i går", "Telefon 7000 3x", "+Løn 35000", "Husleje 9000"]
        case .de: ["Kaffee 4 €", "Spotify 11", "Mittagessen 12 gestern", "Laptop 1200 3x", "+Gehalt 3500", "Miete 900"]
        case .en: ["Coffee $5", "Spotify 11", "Lunch 12 yesterday", "Laptop 1200 3x", "+Salary 5000", "$45 Walmart"]
        }
    }

    /// Ayarlar › Nasıl Kullanılır? — komut örnekleri (açıklamalar katalogdan gelir)
    static var tipCommands: (amount: String, card: String, income: String, yesterday: String, installment: String) {
        switch AppLanguage.code {
        case .tr: ("Kahve 85", "Kahve 85 bonus", "+Maaş 65000", "Market 450 dün", "Telefon 36000 3t")
        case .nb: ("Kaffe 45", "Kaffe 45 dnb", "+Lønn 45000", "Lunsj 150 i går", "Telefon 9000 3x")
        case .sv: ("Kaffe 45", "Kaffe 45 swedbank", "+Lön 35000", "Lunch 120 igår", "Telefon 9000 3x")
        case .da: ("Kaffe 40", "Kaffe 40 danske bank", "+Løn 35000", "Frokost 95 i går", "Telefon 7000 3x")
        case .de: ("Kaffee 4", "Kaffee 4 sparkasse", "+Gehalt 3500", "Mittagessen 12 gestern", "Laptop 1200 3x")
        case .en: ("Coffee 5", "Coffee 5 chase", "+Salary 5000", "Lunch 12 yesterday", "Laptop 1200 3x")
        }
    }

    /// Otomasyon rehberindeki örnek bildirim — rehber bunu gerçek ayrıştırıcıyla okur.
    static var sampleNotice: String {
        switch AppLanguage.code {
        case .tr: "4532 ile biten Bonus kartınızla MIGROS işyerinde 642,50 TL harcama yapılmıştır."
        case .nb: "Kortkjøp 642,50 kr hos KIWI med kort som slutter på 4532"
        case .sv: "Köp 642,50 kr hos ICA Maxi med kort som slutar på 4532"
        case .da: "Køb 642,50 kr. hos NETTO med kort der slutter på 4532"
        case .de: "Kartenzahlung 64,50 € bei REWE mit Karte endend auf 4532"
        case .en: "Card ending in 4532 at Whole Foods for $84.50"
        }
    }
}

// MARK: - Yüzde

enum Percent {
    /// Yerel yüzde biçimi: tr "%62" · en "62%" · de/nb/sv/da "62 %" · çok küçük paylar "<%1" / "<1 %"
    static func string(_ share: Double) -> String {
        let style = FloatingPointFormatStyle<Double>.Percent.percent
            .precision(.fractionLength(0))
            .locale(Locale.current)
        if share > 0, share < 0.01 { return "<" + 0.01.formatted(style) }
        return share.formatted(style)
    }
}
