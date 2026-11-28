//
//  ExpenseParser.swift
//  Kuruş / Cent — Çok dilli (TR + EN; NB / SV / DA / DE yazılı giriş) doğal dil, taksit, dikte ve
//  SMS / Apple Pay motoru. Dikteyle yazıya dökülmüş sayı kelimeleri yalnızca TR ve EN'de okunur
//  (iOS diktesi diğer dillerde tutarları zaten rakamla yazar).
//
//  Hedefler: App + Widget Extension
//
//  Örnekler:
//   "Netflix 229"                          → Netflix · 229 · Abonelik (tekrarlayan)
//   "Telefon 36000 3t" / "Tablet 12000 üç taksit"  → 3 taksit, başlık "Telefon" / "Tablet"
//   "Laptop 1,200.00 in 4 installments"    → 4 × 300 · "Laptop"
//   "Coffee 5 yesterday" / "Kahve 145 dün" → dünün tarihiyle
//   Sesli dikte: "Coffee five dollars" → 5 · "Coffee five cents" → 0,05 · "Cinema one dollar one" → 1, "Cinema"
//                "Kahve yüz kırk beş lira" → 145 · "Market iki yüz" → 200
//   "+Maaş 65000", "İade +450", "+Salary 5000", "Refund +120" → Gelir
//   "4532 ile biten Bonus kartınızla MIGROS işyerinde 642,50 TL harcama yapılmıştır."
//                                          → Migros · ₺642,50 · Bonus ••4532 · Market
//   "Card ending in 4532 at Whole Foods for $84.50"
//                                          → Whole Foods · $84.50 · ••4532 · Groceries
//   "Lunsj 150 kr i går" / "Lunch 120 igår" / "Mittagessen 12 € gestern" → dünün tarihiyle
//   "Kortkjøp 642,50 kr hos KIWI med kort som slutter på 4532" → Kiwi · 642,50 kr · ••4532
//   "Rema 1000 450" → 450 (marka adındaki "1000" tutar sayılmaz) · "1 250,50 kr" → 1250,50
//
//  Kart / banka kuralı: banka ya da kart adı yalnızca TUTARDAN SONRA yazılınca karttır.
//   "Yemek 300 bonus" → Bonus kartı · "Bonus 200" → başlık "Bonus", kart yok
//   "Netflix 15 Chase" → Chase · "Wings 15" / "World Market 30" → kart yok
//   İstisna: SMS / bildirim ya da kart bağlamı ("kartınızla", "kartla", "card", son 4 hane)
//   varsa banka adı metnin herhangi bir yerinde olabilir.
//   Kullanıcının Ayarlar'dan eklediği kart adları ("Nkolay") aynı kuralla eşleşir:
//   "Kahve 85 nkolay" → Nkolay kartı, başlık "Kahve".
//

import Foundation

// MARK: - Sonuç

struct ParsedExpense: Equatable, Sendable {
    var rawText: String
    var title: String
    /// Toplam tutar (taksitliyse tüm taksitlerin toplamı)
    var amount: Decimal?
    /// Metinde açıkça yazılan yabancı para birimi (ör. "$14.50" → "USD"). `nil` → ana para birimi.
    var currencyCode: String?
    var installmentCount: Int = 1
    /// 0 → bugün, -1 → "dün" / "yesterday"
    var dayOffset: Int = 0
    var category: ExpenseCategory = .other
    var brandID: String?
    var cardLast4: String?
    var bankName: String?
    /// Kullanıcının kendi eklediği kart adıyla eşleşme ("Kahve 85 nkolay" → "Nkolay")
    var userCardName: String?
    var isCash: Bool = false
    var isRecurring: Bool = false
    var recurrenceInterval: RecurrenceInterval? = nil
    var isFromSMS: Bool = false

    var isValid: Bool { (amount ?? 0) > 0 }

    var isIncome: Bool { category == .income }

    var brand: Brand? { brandID.flatMap(BrandEngine.brand(id:)) }

    var perInstallment: Decimal? {
        guard let amount else { return nil }
        return (amount / Decimal(max(installmentCount, 1))).rounded(2)
    }

    var cardLabel: String? {
        if isCash { return String(localized: "Cash") }
        switch (userCardName ?? bankName, cardLast4) {
        case let (bank?, last4?): return "\(bank) ••\(last4)"
        case let (bank?, nil): return bank
        case let (nil, last4?): return "\(String(localized: "Card")) ••\(last4)"
        default: return nil
        }
    }

    var compactCardLabel: String? {
        if let cardLast4 { return "••\(cardLast4)" }
        return cardLabel
    }
}

// MARK: - Motor

enum ExpenseParser {

    /// - Parameter userCards: Kullanıcının kart adları (takma ad ya da banka adı). Tutardan sonra
    ///   yazılınca karta bağlanır: "Kahve 85 nkolay" → userCardName "Nkolay".
    static func parse(_ input: String, userCards: [String] = []) -> ParsedExpense? {
        let raw = input
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        let norm = raw.kurusNormalized
        let normTokens = SmartCategoryMatcher.tokens(norm)
        var working = raw
        var result = ParsedExpense(rawText: raw, title: "")

        // 1) Taksit — rakamla: "3t", "3 taksit", "6 taksitli", "3x", "3 installments", "in 4 installments"
        //    ya da dikte: "üç taksit", "on iki taksitle", "four installments", "in twelve installments".
        //    Sayı ve taksit kelimesi başlıktan da temizlenir ("Tablet üç" kalmaz).
        if let m = match(Patterns.installment, in: working),
           let g = m.group(1),
           let count = Int(working[g]),
           (2...48).contains(count) {
            result.installmentCount = count
            working.replaceSubrange(m.whole, with: " ")
        } else if let spoken = extractSpokenInstallment(from: working) {
            result.installmentCount = spoken.count
            working = spoken.cleaned
        }

        // 1b) Tarih: "dün" / "yesterday" / "i går" / "igår" / "gestern" → dün,
        //     "bugün" / "today" / "i dag" / "heute" → bugün (kelime başlıktan çıkar)
        working = working.replacingOccurrences(
            of: #"(?i)(?<![\p{L}\p{N}])i\s+(går|gar|dag|forgårs|förrgår|forgars|forrgar)(?![\p{L}\p{N}])"#,
            with: "i$1", options: .regularExpression
        )
        if let day = extractDayWord(from: working) {
            result.dayOffset = day.offset
            working = day.cleaned
        }

        // 2) Kartın son 4 hanesi: "4532 ile biten", "card ending in 4532", "••4532", "**** 4532"
        for pattern in Patterns.cardLast4 {
            if let m = match(pattern, in: norm), let g = m.group(1) {
                result.cardLast4 = String(norm[g])
                break
            }
        }
        if let last4 = result.cardLast4 {
            working = working.replacingOccurrences(
                of: "(?<!\\d)\(last4)(?!\\d)", with: " ", options: .regularExpression
            )
        }

        // 3) Banka / kart programı → 6b'de, tutarın konumu belli olduktan sonra.

        // 4) Nakit / cash
        result.isCash = ["nakit", "cash", "kontant", "kontanter", "bargeld", "bar bezahlt", "in bar"].contains { norm.containsWord($0) }

        // 4b) Gelir: başta "+" ("+Maaş 65000", "+Salary 5000"), sayıya yapışık "+" ("İade +450",
        //     "Refund +120") ya da gelir kelimeleri. Harfe yapışık "+" ("Disney+ 349") gelir sayılmaz.
        let incomeBySign = raw.hasPrefix("+")
            || raw.range(of: #"(?<![\p{L}\p{N}])\+\s*[$€£₺]?\s*\d"#, options: .regularExpression) != nil
        // "Gelir vergisi" / "Income tax" ödenen bir vergidir, gelir değil.
        let incomeByWord = SmartCategoryMatcher.matches(tokens: normTokens, keywords: Patterns.incomeWords)
            && !SmartCategoryMatcher.matches(tokens: normTokens, keywords: Patterns.incomeExceptions)
        let isIncome = incomeBySign || incomeByWord
        if isIncome { result.installmentCount = 1 }

        // 5) Tutar ve para birimi. Öncelik sırası:
        //    a) rakamla + para birimi etiketli ("642,50 TL", "$14.50", "USD 25.00", "5 dollars")
        //    b) yazıyla + para birimi etiketli — sesli dikte ("five dollars", "yüz kırk beş lira", "five cents")
        //    c) rakamla, etiketsiz → en büyük sayı ("Kahve 145")
        //    d) yazıyla, etiketsiz — metinde hiç rakam yoksa ("Coffee five", "Market iki yüz")
        // Dikte binlik ayracı: "bin lira" → "1.000" → "1000". Ondalık virgül ("109,50") korunur;
        // "14.11.2026" gibi tarihler etkilenmez (yalnızca tam 3 haneden önceki nokta).
        working = working.replacingOccurrences(of: #"(?<=\d)\.(?=\d{3}\b)"#, with: "", options: .regularExpression)
        // İskandinav binlik boşluğu ("1 250,50 kr", "12 000 kr"): yalnızca ardından ondalık ya da
        // para birimi geliyorsa birleştirilir ("Kino 2 150" gibi iki ayrı sayıya dokunulmaz).
        working = mergingSpaceGroupedNumbers(working)
        // Adında sayı geçen markalar ("Rema 1000", "Microsoft 365", "7-Eleven"): bu sayı tutar değildir.
        working = removingBrandNumbers(from: working)

        let candidates: [Candidate] = matches(Patterns.number, in: working).compactMap { m in
            guard let g = m.group(1), let value = decimal(from: String(working[g])), value > 0 else { return nil }
            let tag = currencyTag(for: m.whole, in: working)
            return Candidate(value: value, currency: tag?.code, range: tag?.range ?? m.whole)
        }
        let taggedDigits = candidates.first(where: { $0.currency != nil })
        /// Tutarın `working` içindeki kelime sırası: bu sıradan SONRAKİ kelimeler "tutardan sonra"dır.
        var amountTokenIndex: Int?
        let spoken = taggedDigits == nil ? extractSpokenAmount(from: working) : nil

        if let spoken, spoken.isTagged || candidates.isEmpty {
            result.amount = spoken.value
            result.currencyCode = spoken.currency
            working = spoken.cleaned
            amountTokenIndex = spoken.tokenIndex
        } else if let chosen = taggedDigits ?? candidates.max(by: { $0.value < $1.value }) {
            result.amount = chosen.value
            if let code = chosen.currency, code != Money.homeCurrency {
                result.currencyCode = code
            }
            amountTokenIndex = working[..<chosen.range.lowerBound].split(whereSeparator: \.isWhitespace).count
            working.replaceSubrange(chosen.range, with: " ")
        }

        // 6) Bildirim mi? (Türk banka SMS'i ya da İngilizce banka / Apple Pay bildirimi)
        let isTurkishSMS = norm.contains("isyeri")
            || (norm.contains("harcama") && norm.contains("kart"))
            || (result.cardLast4 != nil && norm.contains("biten"))
        // İngilizce, İskandinav ve Almanca bildirimler aynı "… at / hos / bei <işyeri>" kalıbıyla okunur.
        let isEnglishSMS = SmartCategoryMatcher.matches(tokens: normTokens, keywords: Patterns.englishNoticeWords)
            || (result.cardLast4 != nil && !isTurkishSMS)
        result.isFromSMS = result.cardLast4 != nil || isTurkishSMS || isEnglishSMS

        // 6b) Kart / banka: kullanıcının kart adları ve banka sözlüğü. Normalde yalnızca tutardan
        //     SONRA ("Yemek 300 bonus"); SMS / bildirim ya da kart bağlamında her yerde.
        let cardContext = result.isFromSMS
            || SmartCategoryMatcher.matches(tokens: normTokens, keywords: Patterns.cardContextWords)
        var brandNorm = norm
        if !result.isCash,
           let card = extractCard(from: working, userCards: userCards,
                                  afterToken: amountTokenIndex, anywhere: cardContext) {
            if card.isUserCard {
                result.userCardName = card.name
            } else {
                result.bankName = card.name
            }
            working = card.cleaned
            // "Coffee 5 Apple Card" → marka araması kart adını görmez (Apple markası sanılmaz).
            brandNorm = removingLastPhrase(card.parts, from: norm)
        }

        // 7) Marka
        let brand = BrandEngine.detect(inNormalized: brandNorm)
        result.brandID = brand?.id

        // 8) Başlık
        let title: String
        if let brand {
            title = brand.name
        } else if isTurkishSMS {
            title = extractTurkishMerchant(from: raw)
                ?? "\(result.userCardName ?? result.bankName ?? "Kart") harcaması"
        } else if isEnglishSMS {
            title = extractEnglishMerchant(from: raw) ?? freeTitle(from: working)
        } else {
            title = freeTitle(from: working)
        }

        // 9) Kategori ve tekrarlayan gider / gelir
        if isIncome {
            result.category = .income
            result.isRecurring = SmartCategoryMatcher.matches(tokens: normTokens, keywords: Patterns.recurringIncomeWords)
        } else {
            // Kategori, taksit/kart/tutar ayıklanmış metinden çıkarılır: "3 taksit" içindeki
            // "taksi" önekinin Ulaşım'a düşmesi böylece engellenir.
            result.category = brand?.category ?? inferCategory(working) ?? .other
            result.isRecurring = (brand?.isSubscription ?? false)
                || SmartCategoryMatcher.matches(tokens: normTokens, keywords: Patterns.recurringWords)
            // Kira / aidat gibi konut ödemeleri ve tüm faturalar varsayılan olarak aylık tekrarlar.
            if result.category == .housing
                && SmartCategoryMatcher.matches(tokens: normTokens, keywords: Patterns.recurringHousingWords) {
                result.isRecurring = true
            }
            if result.category == .bills { result.isRecurring = true }
            if result.isRecurring { result.recurrenceInterval = .monthly }
            // Yapay zekâ markasına ek kredi / token alımı tek seferliktir (logo kalır, abonelik değildir).
            if let brand, Patterns.aiBrandIDs.contains(brand.id) {
                // "Claude 500 kredi kartı" içindeki "kredi" ek kredi sayılmaz.
                var oneOffText = norm
                for phrase in Patterns.oneOffAIExceptions {
                    oneOffText = oneOffText.replacingOccurrences(of: phrase, with: " ")
                }
                if SmartCategoryMatcher.matches(tokens: SmartCategoryMatcher.tokens(oneOffText), keywords: Patterns.oneOffAIWords) {
                    result.isRecurring = false
                    result.recurrenceInterval = nil
                    result.category = .technology
                }
            }
        }

        let finalTitle = title.isEmpty ? result.category.title : title
        result.title = String(finalTitle.prefix(42))
        return result
    }

    // MARK: Kategori çıkarımı

    private static func inferCategory(_ text: String) -> ExpenseCategory? {
        let tokens = SmartCategoryMatcher.tokens(text.kurusNormalized)
        // "=" ile başlayan anahtar kelimeler için aksanı korunmuş küçük harfli token'lar ("maç" ≠ "mac")
        let accentTokens = SmartCategoryMatcher.tokens(text.lowercased())
        for rule in Patterns.categoryRules
        where SmartCategoryMatcher.matches(tokens: tokens, keywords: rule.keywords, accentTokens: accentTokens) {
            return rule.category
        }
        return nil
    }

    // MARK: Dikte ile yazılı tutar (TR + EN)

    /// Sayı kelimeleri (normalize): değer < 100
    private static let numberWords: [String: Int] = [
        // Türkçe
        "bir": 1, "iki": 2, "uc": 3, "dort": 4, "bes": 5, "alti": 6, "yedi": 7, "sekiz": 8, "dokuz": 9,
        "on": 10, "yirmi": 20, "otuz": 30, "kirk": 40, "elli": 50, "altmis": 60, "yetmis": 70,
        "seksen": 80, "doksan": 90,
        // English
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30,
        "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    private static let hundredWords: Set<String> = ["yuz", "hundred"]
    private static let thousandWords: Set<String> = ["bin", "thousand"]
    private static let turkishUnits: Set<String> = ["bir", "iki", "uc", "dort", "bes", "alti", "yedi", "sekiz", "dokuz"]

    /// Ana birim kelimeleri → ISO kod ("dollars", "bucks", "lira", "tl", "euro"…)
    private static func majorCurrency(_ word: String) -> String? {
        Money.trailingWords[word] ?? Money.codes[word] ?? (word == "buck" ? "USD" : nil)
    }

    /// Alt birim kelimeleri → ISO kod. "cent" ana para birimi USD/EUR ise onu, değilse USD'yi kullanır.
    private static func subunitCurrency(_ word: String) -> String? {
        switch word {
        case "cent", "cents":
            return ["USD", "EUR"].contains(Money.homeCurrency) ? Money.homeCurrency : "USD"
        case "kurus": return "TRY"
        case "øre", "ore": return Money.kroneCode
        case "penny", "pence": return "GBP"
        default: return nil
        }
    }

    private enum NumberWord: Equatable {
        case value(Int), hundred, thousand, connector, article
    }

    struct SpokenAmount: Equatable {
        let value: Decimal
        /// Ana para biriminden farklıysa ISO kod, değilse `nil`
        let currency: String?
        /// Bir para birimi kelimesine bağlı mı ("five dollars")
        let isTagged: Bool
        /// Sayı ve para birimi kelimeleri çıkarılmış metin
        let cleaned: String
        /// Tutarın `cleaned` içindeki kelime sırası (kart adı tutardan sonra mı?)
        var tokenIndex: Int = 0
    }

    /// Yazıyla söylenmiş tutarı bulur:
    /// "Coffee five dollars" → 5 · "Coffee five cents" → 0,05 · "two dollars fifty cents" → 2,50
    /// "Kahve yüz kırk beş lira" → 145 · "Market iki yüz" → 200 · "Cinema one dollar one" → 1 ("Cinema")
    static func extractSpokenAmount(from text: String) -> SpokenAmount? {
        // Tireli birleşikleri ayır: "twenty-five" → "twenty", "five"
        var raw: [String] = []
        for token in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            let parts = token.split(separator: "-").map(String.init)
            if parts.count > 1, parts.allSatisfy({ numberWords[$0.kurusNormalized.trimmingCharacters(in: .punctuationCharacters)] != nil }) {
                raw.append(contentsOf: parts)
            } else {
                raw.append(token)
            }
        }
        let words = raw.map { $0.kurusNormalized.trimmingCharacters(in: .punctuationCharacters) }
        let count = words.count
        guard count > 0 else { return nil }

        func isCurrencyWord(_ i: Int) -> Bool {
            i < count && (majorCurrency(words[i]) != nil || subunitCurrency(words[i]) != nil)
        }

        // Sözcük türleri
        var kinds: [NumberWord?] = words.map { word in
            if let v = numberWords[word] { return .value(v) }
            if hundredWords.contains(word) { return .hundred }
            if thousandWords.contains(word) { return .thousand }
            if word == "and" { return .connector }
            if word == "a" { return .article }
            return nil
        }
        // "on" hem Türkçe 10 hem İngilizce edat: yalnızca sayı bağlamında sayı sayılır
        // ("on beş" ✓, "yüz on" ✓, "on lira" ✓ — "dinner on me" ✗, "twenty on lunch" ✗)
        for i in 0..<count where words[i] == "on" {
            let afterHundred = i > 0 && (words[i - 1] == "yuz" || words[i - 1] == "bin")
            let beforeUnit = i + 1 < count && turkishUnits.contains(words[i + 1])
            let beforeCurrency = isCurrencyWord(i + 1)
            let loneTurkish = AppLanguage.isTurkish && i == count - 1 && (i == 0 || kinds[i - 1] == nil)
            if !(afterHundred || beforeUnit || beforeCurrency || loneTurkish) { kinds[i] = nil }
        }

        func isNumeric(_ i: Int) -> Bool {
            guard i < count, let kind = kinds[i] else { return false }
            switch kind {
            case .value, .hundred, .thousand: return true
            default: return false
            }
        }

        // Ardışık sayı kelimelerini koşulara (run) ayır
        struct Run { var start: Int; var end: Int; var value: Int; var consumedEnd: Int; var amount: Decimal; var currency: String?; var tagged: Bool }
        var runs: [Run] = []
        var i = 0
        while i < count {
            let startsWithArticle = kinds[i] == .article && (i + 1 < count && (kinds[i + 1] == .hundred || kinds[i + 1] == .thousand))
            guard isNumeric(i) || startsWithArticle else { i += 1; continue }
            var j = i + 1
            while j < count {
                if isNumeric(j) { j += 1; continue }
                if kinds[j] == .connector, isNumeric(j + 1) { j += 1; continue }
                break
            }
            // Değer: "iki yüz" = 2×100, "bin iki yüz" = 1000+200, "twenty five" = 25
            var total = 0
            var current = 0
            for k in i..<j {
                switch kinds[k] {
                case .value(let v)?: current += v
                case .hundred?: current = max(current, 1) * 100
                case .thousand?: total += max(current, 1) * 1000; current = 0
                default: break
                }
            }
            let value = total + current
            var run = Run(start: i, end: j, value: value, consumedEnd: j, amount: Decimal(value), currency: nil, tagged: false)

            // Para birimi: "five dollars" · "five cents" · "two dollars (and) fifty cents"
            if j < count, let code = majorCurrency(words[j]) {
                run.currency = code
                run.tagged = true
                run.consumedEnd = j + 1
                var k = j + 1
                if k < count, kinds[k] == .connector { k += 1 }
                if isNumeric(k) {
                    var m = k
                    var cents = 0
                    while m < count, isNumeric(m) {
                        if case .value(let v)? = kinds[m] { cents += v }
                        m += 1
                    }
                    if m < count, subunitCurrency(words[m]) != nil, cents < 100 {
                        run.amount += Decimal(cents) / 100
                        run.consumedEnd = m + 1
                    }
                }
            } else if j < count, let code = subunitCurrency(words[j]) {
                run.currency = code
                run.tagged = true
                run.amount = Decimal(value) / 100
                run.consumedEnd = j + 1
            }

            if value > 0 { runs.append(run) }
            i = max(run.consumedEnd, j)
        }

        // Etiketli ilk koşu, yoksa sonuncusu ("Bir kahve otuz" → 30)
        guard let chosen = runs.first(where: { $0.tagged }) ?? runs.last else { return nil }

        // Seçilen koşu + para birimi kelimeleri ve aynı değerli dikte tekrarları ("one dollar one") çıkarılır
        var removed = Set<Int>()
        for run in runs where run.start == chosen.start || run.value == chosen.value {
            removed.formUnion(run.start..<run.consumedEnd)
        }
        let cleaned = raw.enumerated().filter { !removed.contains($0.offset) }.map(\.element).joined(separator: " ")

        let currency = chosen.currency.flatMap { $0 == Money.homeCurrency ? nil : $0 }
        let tokenIndex = raw.indices.filter { $0 < chosen.start && !removed.contains($0) }.count
        return SpokenAmount(value: chosen.amount, currency: currency, isTagged: chosen.tagged,
                            cleaned: cleaned, tokenIndex: tokenIndex)
    }

    // MARK: Dikte ile taksit (TR + EN)

    private static let spokenUnits: [String: Int] = [
        // Türkçe
        "bir": 1, "iki": 2, "uc": 3, "dort": 4, "bes": 5, "alti": 6, "yedi": 7, "sekiz": 8, "dokuz": 9,
        // English
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]
    /// Tek başına kullanılan sayılar (EN 10–19)
    private static let spokenTeens: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let spokenTens: [String: Int] = [
        "on": 10, "yirmi": 20, "otuz": 30, "kirk": 40,
        "twenty": 20, "thirty": 30, "forty": 40,
    ]

    /// "Telefon 36000 üç taksit" → (3, "Telefon 36000") · "Laptop 1200 in four installments" → (4, "Laptop 1200")
    /// "on iki taksitle" / "oniki taksit" / "twenty-four installments" da desteklenir.
    private static func extractSpokenInstallment(from text: String) -> (count: Int, cleaned: String)? {
        var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let norms = tokens.map { $0.kurusNormalized.trimmingCharacters(in: .punctuationCharacters) }
        guard let anchor = norms.firstIndex(where: { $0.hasPrefix("taksit") || $0.hasPrefix("installment") }),
              anchor > 0 else { return nil }

        let previous = norms[anchor - 1]
        var value = 0
        var used = 0
        if let unit = spokenUnits[previous] {
            value = unit
            used = 1
            if anchor >= 2, let ten = spokenTens[norms[anchor - 2]] {
                value += ten
                used = 2
            }
        } else if let whole = spokenTeens[previous] ?? spokenTens[previous] {
            value = whole
            used = 1
        } else if let compound = compoundSpokenNumber(previous) {
            value = compound
            used = 1
        }

        guard used > 0, (2...48).contains(value) else { return nil }
        var start = anchor - used
        // "in four installments" → "in" de kalkar
        if start > 0, norms[start - 1] == "in" { start -= 1 }
        tokens.removeSubrange(start...anchor)
        return (value, tokens.joined(separator: " "))
    }

    /// Bitişik / tireli: "onaltı" → 16, "yirmidört" → 24, "twenty-four" → 24
    private static func compoundSpokenNumber(_ word: String) -> Int? {
        let pieces = word.split(separator: "-").map(String.init)
        if pieces.count == 2, let ten = spokenTens[pieces[0]], let unit = spokenUnits[pieces[1]] {
            return ten + unit
        }
        for (tenWord, tenValue) in spokenTens where word.hasPrefix(tenWord) {
            if let unit = spokenUnits[String(word.dropFirst(tenWord.count))] { return tenValue + unit }
        }
        return nil
    }

    // MARK: Tarih kelimeleri

    /// "Kahve 145 dün" → (-1, "Kahve 145") · "Lunch 12 yesterday" → (-1, "Lunch 12")
    private static func extractDayWord(from text: String) -> (offset: Int, cleaned: String)? {
        var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let norms = tokens.map { $0.kurusNormalized.trimmingCharacters(in: .punctuationCharacters) }
        guard let index = norms.firstIndex(where: { Patterns.dayWords[$0] != nil }),
              let offset = Patterns.dayWords[norms[index]] else { return nil }
        tokens.remove(at: index)
        return (offset, tokens.joined(separator: " "))
    }

    // MARK: Sayı ön işleme

    /// "1 250,50 kr" → "1250,50 kr" · "12 000 kr" → "12000 kr" · "Kino 2 150" değişmez.
    static func mergingSpaceGroupedNumbers(_ text: String) -> String {
        let pattern = #"(?<![\d.,])\d{1,3}(?:[ \u00A0\u202F]\d{3})+(?=(?:,\d{1,2})?(?:[ \u00A0\u202F]?(?:kr\b|kr\.|nok\b|sek\b|dkk\b|€|eur\b|kroner|kronor|euro)|,\d))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        var out = text
        for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(m.range, in: out) else { continue }
            out.replaceSubrange(range, with: out[range].filter(\.isNumber))
        }
        return out
    }

    /// Marka adındaki sayıları tutardan önce çıkarır: "Rema 1000 450" → "Rema 450".
    static func removingBrandNumbers(from text: String) -> String {
        var out = text
        for phrase in Patterns.numberedBrandPhrases {
            let words = phrase.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
            let pattern = "(?i)(?<![\\p{L}\\p{N}])" + words.joined(separator: "[\\s-]+") + "(?![\\p{L}\\p{N}])"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for m in regex.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
                guard let range = Range(m.range, in: out) else { continue }
                let kept = out[range].split(whereSeparator: { $0.isWhitespace || $0 == "-" })
                    .filter { !$0.allSatisfy(\.isNumber) }
                    .joined(separator: " ")
                out.replaceSubrange(range, with: kept.isEmpty ? " " : kept)
            }
        }
        return out
    }

    // MARK: Başlık

    private static func freeTitle(from working: String) -> String {
        let stop: Set<String> = [
            "tl", "try", "lira", "nakit", "kart", "karti", "kartla", "kartiyla", "kartim", "kartimla", "ile",
            "taksit", "taksitle", "taksitli", "kredi", "harcama",
            "cash", "card", "installment", "installments",
            "dollar", "dollars", "buck", "bucks", "cent", "cents",
            "kr", "nok", "sek", "dkk", "kroner", "kronor", "krone", "krona", "ore", "øre",
            "kort", "kortet", "karte", "rater", "raten", "avdrag", "afdrag", "kontant", "kontanter", "bargeld",
        ]
        // Tanınan kart / banka adı 6b'de zaten çıkarıldı. Tutardan ÖNCE yazılan banka adı
        // ("Bonus 200", "Wings 15") kart değildir, başlıkta kalır.
        let trimSet = CharacterSet.punctuationCharacters.union(.symbols)
        let raw = working.split(whereSeparator: \.isWhitespace).map(String.init)
        let norms = raw.map { $0.kurusNormalized.trimmingCharacters(in: trimSet) }

        let tokens = zip(raw, norms)
            .filter { _, n in !n.isEmpty && !stop.contains(n) }
            .map { token, _ in token }

        let joined = tokens.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—,.;:/*•+"))
        return joined.capitalizedFirstTR
    }

    // MARK: Kart / banka adı

    struct CardMatch: Equatable {
        /// Görünen ad: banka sözlüğünden kanonik ad ("Yapı Kredi") ya da kullanıcının kart adı
        let name: String
        let isUserCard: Bool
        /// Eşleşen normalize kelimeler ("yapi", "kredi")
        let parts: [String]
        /// Kart adı çıkarılmış metin
        let cleaned: String
    }

    /// Kart adı olamayacak genel kelimeler (kullanıcı kartı adı olarak da yok sayılır)
    static let genericCardNames: Set<String> = [
        "kart", "karti", "card", "nakit", "cash", "tl", "try", "kredi karti", "banka karti",
        "credit card", "debit card", "kort", "kortet", "karte", "kreditkort", "kreditkarte", "bankkort",
        "debitkort", "girokarte", "kontant", "kontanter", "bargeld",
    ]

    /// Kart / banka adını bulur ve metinden çıkarır. `afterToken`: tutarın kelime sırası; ad ancak
    /// bu sıradan sonra başlıyorsa kart sayılır. `anywhere`: SMS / kart bağlamı → konum serbest.
    /// Uzun adlar önce denenir ("Garanti BBVA" > "Garanti"); eşit uzunlukta kullanıcının kartları önce.
    static func extractCard(from working: String, userCards: [String], afterToken: Int?, anywhere: Bool) -> CardMatch? {
        guard anywhere || afterToken != nil else { return nil }
        let trimSet = CharacterSet.punctuationCharacters.union(.symbols)
        func words(_ text: String) -> [String] {
            text.split(whereSeparator: \.isWhitespace)
                .map { String($0).kurusNormalized.trimmingCharacters(in: trimSet) }
                .filter { !$0.isEmpty }
        }

        var tokens = working.split(whereSeparator: \.isWhitespace).map(String.init)
        let norms = tokens.map { $0.kurusNormalized.trimmingCharacters(in: trimSet) }
        let minIndex = anywhere ? 0 : (afterToken ?? 0)

        var candidates: [(parts: [String], name: String, isUser: Bool)] = []
        for name in userCards {
            let parts = words(name)
            let joined = parts.joined(separator: " ")
            guard joined.count >= 2, joined.contains(where: \.isLetter), !genericCardNames.contains(joined) else { continue }
            candidates.append((parts, name.trimmingCharacters(in: .whitespacesAndNewlines), true))
        }
        for bank in Patterns.banks {
            candidates.append((bank.keyword.split(separator: " ").map(String.init), bank.name, false))
        }
        let ordered = candidates.enumerated().sorted { a, b in
            a.element.parts.count != b.element.parts.count
                ? a.element.parts.count > b.element.parts.count
                : a.offset < b.offset
        }.map(\.element)

        for candidate in ordered where candidate.parts.count <= norms.count {
            let length = candidate.parts.count
            guard minIndex <= norms.count - length else { continue }
            for start in minIndex...(norms.count - length)
            where Array(norms[start..<(start + length)]) == candidate.parts {
                tokens.removeSubrange(start..<(start + length))
                return CardMatch(name: candidate.name, isUserCard: candidate.isUser,
                                 parts: candidate.parts, cleaned: tokens.joined(separator: " "))
            }
        }
        return nil
    }

    /// Ayarlar'da "Kart Ekle": yazılan ad bilinen bir bankaysa kanonik adı ("garanti" → "Garanti BBVA").
    static func knownBankName(for name: String) -> String? {
        let normalized = name.kurusNormalized
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters)
        return Patterns.banks.first { $0.keyword == normalized || $0.name.kurusNormalized == normalized }?.name
    }

    /// Normalize metinden bir kelime dizisinin SON geçtiği yeri siler.
    private static func removingLastPhrase(_ parts: [String], from norm: String) -> String {
        guard !parts.isEmpty else { return norm }
        let pattern = "(?<![\\p{L}\\p{N}])"
            + parts.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "[^\\p{L}\\p{N}]+")
            + "(?![\\p{L}\\p{N}])"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let last = regex.matches(in: norm, range: NSRange(norm.startIndex..., in: norm)).last,
              let range = Range(last.range, in: norm) else { return norm }
        var out = norm
        out.replaceSubrange(range, with: " ")
        return out
    }

    /// "4532 ile biten Bonus kartınızla MIGROS TICARET A.S. işyerinde …" → "Migros"
    private static func extractTurkishMerchant(from raw: String) -> String? {
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        let norms = tokens.map { $0.kurusNormalized.trimmingCharacters(in: .punctuationCharacters) }

        guard let anchor = norms.firstIndex(where: {
            $0.hasPrefix("isyeri") || $0.hasPrefix("firmasi") || $0.hasPrefix("magazasi")
        }), anchor > 0 else { return nil }

        var stop: Set<String> = [
            "ile", "kartinizla", "kartinizdan", "kartiniz", "kartinizin", "kartla", "karti",
            "kredi", "banka", "biten", "tarihinde", "saat", "tl", "try", "harcama", "nolu",
            "no'lu", "kartinizi", "tutarinda", "tutarli"
        ]
        Patterns.banks.map { $0.keyword }.filter { !$0.contains(" ") }.forEach { stop.insert($0) }
        let legal: Set<String> = ["a.s", "as", "ltd", "sti", "ltd.sti", "tic", "ticaret", "san", "ve", "a.ş"]

        var picked: [String] = []
        var i = anchor - 1
        while i >= 0, picked.count < 4 {
            let n = norms[i]
            if n.isEmpty || stop.contains(n) || n.contains(where: \.isNumber) { break }
            picked.insert(tokens[i], at: 0)
            i -= 1
        }

        let cleaned = picked.filter {
            !legal.contains($0.kurusNormalized.trimmingCharacters(in: .punctuationCharacters))
        }
        guard !cleaned.isEmpty else { return nil }

        return cleaned.joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters)
            .lowercased(with: Locale(identifier: "en_US"))
            .capitalized(with: Locale(identifier: "tr_TR"))
    }

    /// "spent $18.40 at STARBUCKS" → "Starbucks" · "Card ending in 4532 at Whole Foods for $84.50" → "Whole Foods"
    private static func extractEnglishMerchant(from raw: String) -> String? {
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        let norms = tokens.map { $0.kurusNormalized.trimmingCharacters(in: .punctuationCharacters) }
        guard let anchor = norms.firstIndex(where: { ["at", "@", "hos", "bei"].contains($0) }) ?? tokens.firstIndex(of: "@"),
              anchor + 1 < tokens.count else { return nil }

        let stop: Set<String> = [
            "for", "on", "with", "using", "via", "card", "ending", "was", "has", "have", "been",
            "is", "your", "from", "of", "and", "approved", "declined", "today", "yesterday",
            // NB / SV / DA / DE
            "med", "mit", "kort", "kortet", "karte", "som", "der", "pa", "auf", "um", "am", "kl", "uhr",
            "kr", "nok", "sek", "dkk", "eur", "igar", "idag", "gestern", "heute",
        ]
        let legal: Set<String> = ["inc", "llc", "ltd", "co", "corp", "plc", "as", "asa", "ab", "aps", "gmbh", "ag", "kg"]

        var picked: [String] = []
        var i = anchor + 1
        while i < tokens.count, picked.count < 4 {
            let token = tokens[i]
            let n = norms[i]
            if n.isEmpty || stop.contains(n) || n.contains(where: \.isNumber)
                || token.contains(where: { "$€£₺:".contains($0) }) { break }
            if !legal.contains(n) { picked.append(token.trimmingCharacters(in: .punctuationCharacters)) }
            if let last = token.last, ".,;:!".contains(last) { break }
            i += 1
        }
        guard !picked.isEmpty else { return nil }

        let name = picked.joined(separator: " ")
        // Yalnızca tamamı büyük/küçük harfse düzelt ("STARBUCKS" → "Starbucks"); "Whole Foods" olduğu gibi kalır.
        let letters = name.filter(\.isLetter)
        let uniform = letters == letters.uppercased() || letters == letters.lowercased()
        return uniform
            ? name.lowercased(with: Locale(identifier: "en_US")).capitalized(with: Locale(identifier: "en_US"))
            : name
    }

    // MARK: Tutar yardımcıları

    private struct Candidate {
        let value: Decimal
        /// Etiketlenen para birimi (ISO); `nil` → etiketsiz
        let currency: String?
        /// Sayı + para birimi etiketi birlikte (başlıktan birlikte silinir)
        let range: Range<String.Index>
    }

    /// Her iki ondalık sistemi de okur:
    /// TR "1.250,75" → 1250.75 · "642,50" → 642.5 · "12.000" → 12000
    /// EN "1,250.75" → 1250.75 · "642.50" → 642.5 · "1,250" → 1250
    static func decimal(from token: String) -> Decimal? {
        var s = token
        let hasComma = s.contains(",")
        let hasDot = s.contains(".")

        if hasComma && hasDot {
            // Son görünen ayırıcı ondalıktır.
            let lastComma = s.lastIndex(of: ",")!
            let lastDot = s.lastIndex(of: ".")!
            if lastComma > lastDot {
                s = s.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
            } else {
                s = s.replacingOccurrences(of: ",", with: "")
            }
        } else if hasComma {
            // "1,250" / "12,000,000" → binlik (EN) · "642,50" → ondalık (TR)
            if s.range(of: #"^\d{1,3}(,\d{3})+$"#, options: .regularExpression) != nil {
                s = s.replacingOccurrences(of: ",", with: "")
            } else {
                s = s.replacingOccurrences(of: ",", with: ".")
            }
        } else if hasDot, s.range(of: #"^\d{1,3}(\.\d{3})+$"#, options: .regularExpression) != nil {
            // "12.000" → binlik (TR) · "642.50" → ondalık (EN)
            s = s.replacingOccurrences(of: ".", with: "")
        }
        return Decimal(string: s, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Sayının hemen önünde ya da ardında para birimi var mı? Varsa ISO kodu ve sayıyla birlikte aralığı.
    /// Sembol ($ € £ ₺) ve kod (TL, TRY, USD, EUR, GBP) iki yönde; "dolar/dollars/euro/pounds/lira"
    /// gibi kelimeler yalnızca sayıdan SONRA geçerlidir.
    private static func currencyTag(for range: Range<String.Index>, in text: String) -> (code: String, range: Range<String.Index>)? {
        let isGap: (Character) -> Bool = { $0 == " " || $0 == "\u{00A0}" }

        // Sonra
        var i = range.upperBound
        while i < text.endIndex, isGap(text[i]) { i = text.index(after: i) }
        if i < text.endIndex {
            if let code = Money.symbols[String(text[i])] {
                return (code, range.lowerBound..<text.index(after: i))
            }
            var j = i
            while j < text.endIndex, text[j].isLetter { j = text.index(after: j) }
            if j > i {
                let word = String(text[i..<j]).kurusNormalized
                if let code = Money.codes[word] ?? Money.trailingWords[word] {
                    return (code, range.lowerBound..<j)
                }
            }
        }

        // Önce
        var k = range.lowerBound
        while k > text.startIndex, isGap(text[text.index(before: k)]) { k = text.index(before: k) }
        if k > text.startIndex {
            let p = text.index(before: k)
            if let code = Money.symbols[String(text[p])] {
                return (code, p..<range.upperBound)
            }
            var start = k
            while start > text.startIndex, text[text.index(before: start)].isLetter { start = text.index(before: start) }
            if start < k, let code = Money.codes[String(text[start..<k]).kurusNormalized] {
                return (code, start..<range.upperBound)
            }
        }
        return nil
    }

    // MARK: Regex yardımcıları

    private struct Match {
        let whole: Range<String.Index>
        let groups: [Range<String.Index>?]

        func group(_ index: Int) -> Range<String.Index>? {
            index >= 1 && index - 1 < groups.count ? groups[index - 1] : nil
        }
    }

    private static func match(_ pattern: String, in text: String) -> Match? {
        matches(pattern, in: text).first
    }

    private static func matches(_ pattern: String, in text: String) -> [Match] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { m in
            guard let whole = Range(m.range, in: text) else { return nil }
            let groups = (0..<max(m.numberOfRanges - 1, 0)).map { Range(m.range(at: $0 + 1), in: text) }
            return Match(whole: whole, groups: groups)
        }
    }
}

// MARK: - Desenler ve sözlükler

private enum Patterns {
    /// "3t", "3 taksit", "6 taksitli", "3x", "3 installments", "in 4 installments"
    /// NB/DA "3 avdrag" / "3 rater" · SV "3 delbetalningar" · DE "3 Raten" / "in 3 Raten"
    static let installment = #"(?:\b(?:in|i)\s+)?(?<![\d.,])(\d{1,2})\s*(?:taksit\w*|installments?|raten|rater|avdrag|afdrag|delbetal\w*|avbetal\w*|tk|t|x)(?![\p{L}\d])"#

    /// TR binlik "1.250,50" · EN binlik "1,250.50" · sade "642,50" / "642.50" / "36000"
    static let number = #"(?<![\p{L}\d.,:/])(\d{1,3}(?:\.\d{3})+(?:,\d{1,2})?|\d{1,3}(?:,\d{3})+(?:\.\d{1,2})?|\d+(?:[.,]\d{1,2})?)(?![\d:/]|[.,]\d)"#

    /// Normalize edilmiş metin üzerinde çalışır.
    static let cardLast4: [String] = [
        #"(\d{4})\s*ile\s*biten"#,
        #"ending\s*(?:in|with)?\s*:?\s*(\d{4})(?!\d)"#,
        #"(?:\*{2,}|•{2,}|x{3,})\s?(\d{4})(?!\d)"#,
        #"son\s*(?:4|dort)\s*hane\w*\s*:?\s*(\d{4})"#,
        #"(\d{4})\s*(?:no'?lu|numarali)\s*kart"#,
        // NB / DA "slutter på 4532" · SV "slutar på 4532" · DE "endend auf 4532" / "endet auf 4532"
        #"(?:slutter|slutar|ender)\s*(?:pa|med)\s*:?\s*(\d{4})(?!\d)"#,
        #"(?:endend|endet|endet mit)\s*(?:auf|mit|in)?\s*:?\s*(\d{4})(?!\d)"#,
    ]

    /// İngilizce banka / Apple Pay bildirimlerini ele veren ifadeler
    static let englishNoticeWords = [
        "ending in", "card ending", "spent!", "purchase!", "transaction!", "charged!", "debit card", "credit card",
        // NB / SV / DA / DE
        "kortkjop", "kortkob", "kortkop", "korttransaksjon", "korttransaktion", "kartenzahlung", "kartenumsatz",
        "slutter pa", "slutar pa", "endend auf",
    ]

    /// Kart bağlamı: bu kelimeler varsa banka adı tutardan önce de yazılabilir ("Bonus kartla 200").
    static let cardContextWords = [
        "kart!", "karti!", "kartla!", "kartiyla!", "kartim!", "kartimla!", "kartimdan!",
        "kartiniz!", "kartinizla!", "kartinizdan!", "card!", "cards!",
        "kort!", "kortet!", "kreditkort", "karte!", "karten!", "kreditkarte",
    ]

    /// Önce kart programları (Bonus, World…), sonra bankalar. Keyword: normalize, boşlukla ayrılmış
    /// kelimeler. Uzun adlar eşleşmede önce denenir ("garanti bbva" > "garanti").
    static let banks: [(keyword: String, name: String)] = [
        ("bonus", "Bonus"), ("world", "World"), ("maximum", "Maximum"), ("axess", "Axess"),
        ("cardfinans", "CardFinans"), ("paraf", "Paraf"), ("bankkart", "Bankkart"),
        ("advantage", "Advantage"), ("wings", "Wings"), ("miles&smiles", "Miles&Smiles"),
        ("shop&fly", "Shop&Fly"), ("enpara", "Enpara"), ("papara", "Papara"),
        ("garanti", "Garanti BBVA"), ("akbank", "Akbank"), ("yapi kredi", "Yapı Kredi"),
        ("is bankasi", "İş Bankası"), ("isbank", "İş Bankası"), ("ziraat", "Ziraat"),
        ("halkbank", "Halkbank"), ("vakifbank", "VakıfBank"), ("qnb", "QNB"),
        ("denizbank", "DenizBank"), ("teb", "TEB"), ("ing", "ING"),
        ("kuveyt turk", "Kuveyt Türk"), ("albaraka", "Albaraka"),
        ("garanti bbva", "Garanti BBVA"), ("finansbank", "QNB"), ("qnb finansbank", "QNB"),
        // Yabancı bankalar (İngilizce ve Avrupa kullanıcıları)
        ("chase", "Chase"), ("american express", "Amex"), ("amex", "Amex"),
        ("citibank", "Citi"), ("citi", "Citi"), ("capital one", "Capital One"),
        ("discover", "Discover"), ("bank of america", "Bank of America"), ("bofa", "Bank of America"),
        ("wells fargo", "Wells Fargo"), ("us bank", "U.S. Bank"), ("apple card", "Apple Card"),
        ("barclaycard", "Barclays"), ("barclays", "Barclays"), ("hsbc", "HSBC"),
        ("lloyds", "Lloyds"), ("natwest", "NatWest"), ("monzo", "Monzo"),
        ("revolut", "Revolut"), ("n26", "N26"), ("wise", "Wise"), ("santander", "Santander"),
        ("deutsche bank", "Deutsche Bank"), ("bnp paribas", "BNP Paribas"),
        // Norge / Sverige / Danmark
        ("dnb", "DNB"), ("nordea", "Nordea"), ("sparebank 1", "SpareBank 1"), ("sbanken", "Sbanken"),
        ("handelsbanken", "Handelsbanken"), ("seb", "SEB"), ("swedbank", "Swedbank"),
        ("lansforsakringar", "Länsförsäkringar"), ("danske bank", "Danske Bank"), ("jyske bank", "Jyske Bank"),
        ("nykredit", "Nykredit"), ("sydbank", "Sydbank"), ("lunar", "Lunar"), ("bank norwegian", "Bank Norwegian"),
        ("klarna", "Klarna"), ("vipps", "Vipps"), ("mobilepay", "MobilePay"), ("swish", "Swish"),
        // Deutschland
        ("sparkasse", "Sparkasse"), ("volksbank", "Volksbank"), ("commerzbank", "Commerzbank"),
        ("dkb", "DKB"), ("comdirect", "comdirect"), ("postbank", "Postbank"), ("consorsbank", "Consorsbank"),
        ("ing diba", "ING"), ("hypovereinsbank", "HypoVereinsbank"), ("trade republic", "Trade Republic"),
    ]

    /// Adında tek başına sayı geçen markalar — bu sayı tutar olarak okunmaz.
    static let numberedBrandPhrases = ["rema 1000", "microsoft 365", "office 365", "7 eleven", "7-eleven"]

    /// "dün" / "yesterday" → -1 · "bugün" / "today" → 0
    /// NB/DA "i går" · SV "igår" · DE "gestern" (iki kelimelik ifadeler 1b'de birleştirilir: "i går" → "igår")
    static let dayWords: [String: Int] = [
        "dun": -1, "yesterday": -1, "bugun": 0, "today": 0,
        "igar": -1, "idag": 0, "iforgars": -2, "iforrgar": -2,
        "gestern": -1, "heute": 0, "vorgestern": -2,
    ]

    static let recurringWords = [
        "abonelik", "aylik", "uyelik", "premium", "subscription", "monthly", "membership",
        "abonnement", "abonnemang", "prenumeration", "manedlig", "manatlig", "manadlig", "monatlich",
        "medlemskap", "medlemskab", "mitgliedschaft",
    ]

    /// Konut kategorisinde aylık tekrarlayan ödemeler (tadilat, çilingir, depozito… tek seferlidir).
    static let recurringHousingWords = [
        "kira", "ev kirası", "aidat", "site aidatı", "apartman aidatı",
        "rent", "mortgage", "hoa",
        "husleie", "hyra!", "hyran", "husleje", "miete", "warmmiete", "kaltmiete", "boliglån", "bolån",
        "fellesutgifter", "felleskostnader", "månadsavgift", "fællesudgifter", "hausgeld",
    ]

    /// Ek kredi / token alımı tek seferlik sayılan yapay zekâ markaları (marka kimlikleri).
    static let aiBrandIDs: Set<String> = [
        "chatgpt", "claude", "cursor", "perplexity", "midjourney", "gemini", "grok", "mistral", "github",
    ]
    /// Yapay zekâ markasıyla birlikte geçince harcamayı tek seferlik yapan kelimeler ("!" → tam kelime).
    static let oneOffAIWords = [
        "extra!", "ekstra!", "ek!", "ilave", "kredi!", "kredisi", "token", "tokens", "credit", "credits",
        "top-up", "topup", "top up", "usage", "overage",
        // NB / SV / DA / DE
        "tilleggs", "ekstrakreditter", "kreditter", "påfyll", "krediter", "påfyllning", "optankning",
        "zusatz", "zusätzlich", "guthaben", "aufladen",
    ]
    /// Kredi kelimesi geçse de ek kredi olmayan ifadeler (normalize; kart ödemesi).
    static let oneOffAIExceptions = [
        "kredi kart", "kredikart", "credit card", "creditcard", "kreditkort", "kreditkarte", "kredittkort",
    ]

    /// Gelir kelimeleri ("!" → tam kelime). "Bonus" bir kart adı olduğu için bilinçli olarak yok.
    static let incomeWords = [
        "maas", "gelir", "iade", "prim!", "ikramiye", "kira geliri",
        "salary", "income", "refund", "paycheck", "payroll", "reimbursement",
        // NB / SV / DA / DE
        "lønn!", "lonn!", "lön!", "løn!", "inntekt", "inkomst", "indkomst", "refusjon", "tilbakebetaling",
        "aterbetalning", "aterbaring", "refusion", "tilbagebetaling", "gehalt", "lohn!", "einkommen",
        "erstattung", "ruckerstattung", "gutschrift", "feriepenger", "semesterersattning", "feriepenge",
        "barnetrygd", "barnbidrag", "børnepenge", "kindergeld",
    ]
    static let recurringIncomeWords = [
        "maas", "kira geliri", "salary", "paycheck", "payroll",
        "lønn!", "lonn!", "lön!", "løn!", "gehalt", "lohn!", "barnetrygd", "barnbidrag", "børnepenge", "kindergeld",
    ]

    /// Gelir kelimesi geçse de gider olanlar
    static let incomeExceptions = [
        "gelir vergisi", "gelir idaresi", "income tax",
        "inntektsskatt", "inkomstskatt", "indkomstskat", "einkommensteuer", "lohnsteuer",
    ]

    struct CategoryRule {
        let category: ExpenseCategory
        /// Doğal dilde yazılır; eşleştirmeden önce normalize edilir ("kulaklık" = "kulaklik").
        /// Sonu "!" ile biten kelime yalnızca tam kelime olarak eşleşir (bkz. SmartCategoryMatcher).
        let keywords: [String]
    }

    /// Sıra önemlidir; ilk eşleşen kural kazanır:
    /// "rent a car" → Ulaşım ("rent" Fatura'dan önce) · "telefon faturası" → Fatura (Teknoloji'den önce)
    /// "yarım ekmek" → Yemek (Birikim'den önce) · "uber eats" → Yemek ("uber" Ulaşım'dan önce)
    /// "metro market" → Market · "şarj istasyonu" → Ulaşım · "gas bill" → Fatura, "gas" → Ulaşım
    static let categoryRules: [CategoryRule] = [
        // 0. ARAÇ KİRALAMA / BAKIMI (Konut'taki "rent", "kira", "maintenance"dan önce yakalanmalı)
        CategoryRule(category: .transport, keywords: [
            "araç kiralama", "rent a car", "car rental", "car maintenance", "araç bakımı",
            "kasko", "trafik sigortası", "car insurance", "auto insurance",
            // NB / SV / DA / DE
            "bilutleie", "biluthyrning", "biludlejning", "mietwagen", "autovermietung", "bilverksted", "bilservice", "eu-kontroll", "tüv", "inspektion", "bilforsikring", "bilförsäkring", "kfz-versicherung",
        ]),
        // 1. FATURA — yalnızca elektrik, su, doğalgaz, internet ve telefon — BILLS
        CategoryRule(category: .bills, keywords: [
            "fatura", "elektrik", "gediz", "enerjisa", "ck boğaziçi",
            "su faturası", "izsu", "iski", "aski", "doğalgaz", "igdaş", "izmirgaz", "başkentgaz",
            "internet", "fiber", "superonline", "turknet", "kablonet", "millenicom",
            "telekom", "hat faturası", "telefon faturası", "kontör",
            // English
            "electricity", "electric bill", "water", "water bill",
            "gas bill", "utility", "utilities", "wifi", "phone bill", "internet bill",
            "verizon", "tmobile", "t mobile", "at&t", "att", "comcast", "xfinity",
            // NB / SV / DA / DE
            "strøm", "strømregning", "ström", "elräkning", "elregning", "strom", "stromrechnung", "fjernvarme", "fjärrvärme", "internett", "bredbånd", "bredband", "telenor", "telia", "tele2", "yousee", "o2!", "1&1", "nettleie", "mobilregning", "handyrechnung", "nebenkosten", "vannavgift", "kommunale avgifter",
        ]),
        // 1a. VERGİ & RESMİ ÖDEMELER — TAX & GOVERNMENT
        //     Konut'tan önce: "emlak vergisi" Konut'taki "emlak"a düşmez.
        //     "harç" yalnızca tam kelime: önek olsa "harcama"yı yakalardı.
        CategoryRule(category: .tax, keywords: [
            "vergi", "mtv", "motorlu taşıtlar vergisi", "emlak vergisi", "gelir vergisi", "kurumlar vergisi",
            "damga vergisi", "kdv", "vergi dairesi", "gib", "trafik cezası", "ceza", "otopark cezası",
            "noter", "harç!", "harcı!", "tapu", "pasaport harcı", "ehliyet", "nüfus", "e-devlet",
            "sgk", "bağkur",
            // English
            "tax", "taxes", "income tax", "property tax", "council tax", "sales tax", "irs", "hmrc",
            "dmv", "traffic fine", "parking fine", "speeding fine", "parking ticket", "speeding ticket",
            "traffic ticket", "court fee", "notary", "passport fee", "visa fee", "drivers license",
            "driver's license", "license renewal", "car registration", "vehicle registration", "toll fine",
            // NB / SV / DA / DE
            "skatt", "skat!", "inntektsskatt", "inkomstskatt", "indkomstskat", "einkommensteuer", "lohnsteuer", "restskatt", "restskat", "steuer", "steuern", "finanzamt", "skatteetaten", "skatteverket", "parkeringsbot", "fartsbot", "bøter", "böter", "bußgeld", "bussgeld", "strafzettel", "trafikkbot", "nrk-lisens", "rundfunkbeitrag", "gez!", "trängselskatt", "kfz-steuer",
        ]),
        // 1b. KONUT — KİRA, AİDAT, EV BAKIM / ONARIM — HOUSING
        //     "Kira 25000", "Aidat 1850", "Rent 1500", "HOA 300" artık Fatura sayılmaz.
        CategoryRule(category: .housing, keywords: [
            "kira", "ev kirası", "aidat", "site aidatı", "apartman aidatı", "site yönetimi", "depozito",
            "emlak", "emlakçı", "kombi", "petek", "tesisat", "tadilat", "çilingir", "nakliye", "boya badana",
            "dask", "konut sigortası",
            // English
            "rent", "mortgage", "hoa", "maintenance", "landlord", "security deposit", "property management",
            "plumber", "locksmith", "movers", "home repair", "home insurance", "renters insurance",
            // NB / SV / DA / DE
            "husleie", "hyra!", "hyran", "husleje", "miete", "warmmiete", "kaltmiete", "boliglån", "bolån", "fellesutgifter", "felleskostnader", "månadsavgift", "fællesudgifter", "hausgeld", "innboforsikring", "hemförsäkring", "indboforsikring", "hausratversicherung", "rørlegger", "rörmokare", "handwerker", "flyttebyrå",
        ]),
        // 2. KAHVE — COFFEE
        CategoryRule(category: .coffee, keywords: [
            "kahve", "espresso", "latte", "americano", "cappuccino", "mocha", "filtre kahve",
            "türk kahvesi", "çay", "espresso lab", "espressolab", "tchibo", "arabica",
            "nero!", "caffe nero", "caribou", "kafe", "cafe",
            "coffee", "dunkin", "peets", "tim hortons",
            // NB / SV / DA / DE
            "kaffe", "kaffee", "espresso house", "kaffebrenneriet", "waynes", "joe & the juice", "baresso", "fika", "kaffebar",
        ]),
        // 3. YEME & İÇME — FOOD
        CategoryRule(category: .food, keywords: [
            "yemek", "öğle yemeği", "akşam yemeği", "kahvaltı", "brunch", "restoran", "lokanta",
            "esnaf lokantası", "kebap", "kebab", "döner", "iskender", "lahmacun", "pide", "simit",
            "burger", "hamburger", "pizza", "sushi", "makarna", "salata", "çorba", "köfte",
            "kokoreç", "midye", "mantı", "tatlı", "baklava", "pastane", "kruvasan", "mado", "ekmek",
            "mcdonalds", "popeyes", "kfc", "dominos", "little caesars", "arbys", "happy moons",
            "bigchefs", "midpoint", "tavuk dünyası", "baydöner",
            "getiryemek", "getir yemek", "trendyol yemek", "migros yemek",
            // English
            "lunch", "dinner", "breakfast", "restaurant", "chipotle", "uber eats", "doordash", "grubhub",
            "deliveroo", "bakery", "sandwich", "tacos", "takeout",
            // NB / SV / DA / DE
            "mat!", "lunsj", "middag", "frokost", "frukost", "aftensmad", "frühstück", "mittagessen", "abendessen", "essen!", "restaurang", "takeaway", "foodora", "lieferando", "bakeri", "bageri", "bäckerei", "konditori", "pølse", "gatekjøkken", "smørrebrød", "imbiss", "currywurst", "kantine", "kantina",
        ]),
        // 4. MARKET & EV — GROCERIES
        CategoryRule(category: .market, keywords: [
            "market", "süpermarket", "macrocenter", "macro", "carrefour", "a101", "bim", "şok",
            "file!", "tarım kredi", "metro market", "onur market", "bakkal", "büfe", "manav",
            "pazar", "kasap", "şarküteri", "kuruyemiş", "fırın", "damacana", "erikli", "sırma",
            "su!", "getirbüyük", "istegelsin", "banabi", "yemeksepeti market", "trendyol hızlı market",
            "deterjan", "temizlik", "tuvalet kağıdı", "poşet",
            // English
            "grocery", "groceries", "supermarket", "whole foods", "trader joes", "trader joe", "walmart",
            "target", "costco", "aldi", "lidl", "tesco", "sainsburys", "sainsbury", "kroger", "safeway",
            "sam's club", "sams club",
            // NB / SV / DA / DE
            "dagligvare", "dagligvarer", "matvarer", "matbutikk", "livsmedel", "matvaror", "matbutik", "supermarkt", "lebensmittel", "einkauf", "rema", "kiwi", "meny", "coop", "extra!", "obs!", "bunnpris", "joker!", "spar!", "ica", "willys", "hemköp", "city gross", "netto", "føtex", "bilka", "irma", "rewe", "edeka", "penny", "kaufland", "nahkauf", "oda!", "mathem", "nemlig", "picnic",
        ]),
        // 5. SEYAHAT — TRAVEL
        CategoryRule(category: .travel, keywords: [
            "uçak", "otel", "pansiyon", "pegasus", "sunexpress", "ajet", "tatil", "airbnb",
            "booking", "vize", "pasaport", "obilet",
            "hotel", "vacation",
            // NB / SV / DA / DE
            "fly!", "flyg", "flybillett", "flygbiljett", "flug", "flüge", "hotell", "ferie", "semester", "urlaub", "reise", "resa!", "rejse", "sas!", "norwegian", "ryanair", "lufthansa", "eurowings", "widerøe", "finnair", "hurtigruten", "ferge", "färja", "færge", "fähre",
        ]),
        // 6. BİRİKİM & YATIRIM — SAVINGS (harcama toplamını şişirmez)
        CategoryRule(category: .savings, keywords: [
            "birikim", "yatırım", "altın", "gümüş", "gram!", "çeyrek", "yarım!", "tam!", "tam altın",
            "ata altın", "cumhuriyet", "ons!", "bilezik", "kuyumcu",
            "döviz", "dolar", "euro", "sterlin", "frank", "usd", "eur",
            "hisse", "bist", "borsa", "temettü", "fon!", "tefas", "mevduat", "kumbara",
            "bes!", "bireysel emeklilik", "kripto", "bitcoin", "btc", "eth", "midas",
            // English
            "gold", "silver", "stock", "stocks", "etf", "sp500", "s&p 500", "s&p", "crypto", "savings",
            "investment", "invest", "401k", "roth", "ira!", "vanguard", "fidelity", "robinhood",
            // NB / SV / DA / DE
            "sparing", "sparekonto", "sparande", "sparkonto", "opsparing", "sparen!", "sparplan", "aksjer", "aksje", "aktier", "aktie", "aktien", "fond", "fonder", "fonds", "indeksfond", "indexfond", "nordnet", "avanza", "saxo", "trade republic", "scalable", "bsu!", "isk!", "pensjon", "pension", "gull!", "guld!",
        ]),
        // 7. ULAŞIM & ARAÇ — TRANSPORT
        CategoryRule(category: .transport, keywords: [
            "benzin", "mazot", "motorin", "dizel", "lpg", "otogaz", "yakıt", "akaryakıt",
            "şarj istasyonu", "zes", "trugo", "shell", "opet", "petrol", "petrol ofisi", "bp",
            "aytemiz", "go yakıt", "otopark", "ispark", "vale", "oto yıkama",
            "hgs", "ogs", "otoyol", "köprü", "avrasya", "osmangazi",
            "lastik", "jant", "periyodik bakım", "tüvtürk", "çekici",
            "taksi", "bitaksi", "uber", "martı", "binbin",
            "otobüs", "metro", "metrobüs", "tramvay", "izban", "marmaray", "vapur", "feribot",
            "ido", "budo", "istanbulkart", "izmirimkart", "ankarakart", "akbil", "dolmuş", "minibüs",
            "tren", "yht", "kamil koç",
            // English
            "lyft", "taxi", "cab", "gas", "fuel", "chevron", "exxon", "parking", "toll", "subway",
            "train", "flight", "airline", "delta", "united", "bus", "ferry",
            // NB / SV / DA / DE
            "bensin", "drivstoff", "drivmedel", "brændstof", "tanken", "tankstelle", "lading", "ladestasjon", "laddning", "opladning", "ladesäule", "circle k", "preem", "okq8", "st1", "uno-x", "aral", "esso", "jet!", "parkering", "parken", "parkhaus", "easypark", "bom!", "bompenger", "autopass", "maut", "vignette", "taxa", "tog!", "=tåg", "zug", "bahn", "deutsche bahn", "db!", "vy!", "sj!", "dsb", "ruter", "skyss", "atb!", "sl!", "skånetrafiken", "västtrafik", "rejsekort", "bvg", "mvv", "hvv", "deutschlandticket", "buss", "trikk", "t-bane", "tunnelbana", "s-bahn", "u-bahn", "flytoget", "månedskort", "periodekort", "månadskort", "monatskarte", "elsparkesykkel", "voi!", "tier!",
        ]),
        // 8. ABONELİK & DİJİTAL SERVİSLER — SUBSCRIPTIONS
        CategoryRule(category: .subscription, keywords: [
            "abonelik", "üyelik", "apple music", "apple one", "app store", "google one",
            "prime!", "blutv", "exxen", "gain!", "mubi", "tod!", "beinsports", "tabii",
            "claude", "copilot", "cursor", "midjourney", "adobe", "canva", "notion",
            "subscription", "membership", "hbo", "hulu", "paramount", "peacock",
            // NB / SV / DA / DE
            "abonnement", "abonnemang", "prenumeration", "abo!", "viaplay", "tv 2 play", "tv2 play", "tv4 play", "skyshowtime", "dazn", "rtl+", "joyn", "bookbeat", "mofibo", "nextory", "readly",
        ]),
        // 9. EĞLENCE — ENTERTAINMENT
        // "=" öneki: aksan korunarak eşleşir — "maç" (Eğlence) ile "Mac" (Teknoloji) karışmaz.
        CategoryRule(category: .entertainment, keywords: [
            "sinema", "bilet", "konser", "tiyatro", "oyun", "bowling", "müze",
            "=maç", "=maçı", "=maça", "=maç bileti", "festival",
            "movie", "cinema", "concert", "theater", "theatre", "ticket", "tickets", "museum",
            "game", "baseball", "basketball", "football", "soccer", "match", "stadium",
            "event", "party", "bar", "pub", "club",
            // NB / SV / DA / DE
            "kino", "konsert", "konzert", "teater", "billett", "biljett", "billet", "eintritt", "fotball", "fotboll", "fodbold", "fußball", "fussball", "tivoli", "fornøyelsespark", "nöjespark", "zoo!", "ticketmaster", "billetlugen", "eventim",
        ]),
        // 10. SAĞLIK & ECZANE — HEALTH
        CategoryRule(category: .health, keywords: [
            "eczane", "ilaç", "vitamin", "doktor", "hastane", "muayene", "tahlil", "diş!", "dişçi",
            "diş hekimi", "dişhekimi", "gözlük", "optik", "lens", "fizyoterapi", "diyetisyen",
            "psikolog", "masaj", "spor salonu", "gym!", "macfit", "pilates", "veteriner",
            "sağlık sigortası", "health insurance",
            // English
            "pharmacy", "cvs", "walgreens", "boots", "medicine", "doctor", "dentist", "hospital",
            "clinic", "fitness", "vet", "therapy",
            // NB / SV / DA / DE
            "apotek", "apotheke", "lege!", "legevakt", "legetime", "läkare", "vårdcentral", "læge", "arzt", "ärztin", "tannlege", "tandläkare", "tandlæge", "zahnarzt", "fysioterapeut", "fysioterapi", "physiotherapie", "optiker", "briller", "glasögon", "brille", "treningssenter", "sats!", "elixia", "fitness24seven", "friskis", "fitx", "mcfit", "urban sports club", "dyrlege", "veterinär", "dyrlæge", "tierarzt", "medisin", "medicin", "medikamente", "zuzahlung",
        ]),
        // 11. EĞİTİM — EDUCATION
        CategoryRule(category: .education, keywords: [
            "kurs", "kitap", "okul", "udemy", "eğitim", "kırtasiye", "ders",
            "course", "tuition", "books", "school",
            // NB / SV / DA / DE
            "bok!", "bøker", "böcker", "bog!", "bøger", "buch", "bücher", "skole", "skola", "schule", "universitet", "universität", "semesteravgift", "semestergebühr", "nachhilfe", "barnehage", "förskola", "børnehave", "sfo!", "kita!", "kindergarten",
        ]),
        // 12. TEKNOLOJİ & ELEKTRONİK — TECH
        CategoryRule(category: .technology, keywords: [
            "tablet", "ipad", "iphone", "telefon", "macbook", "laptop", "bilgisayar", "monitör",
            "ekran", "klavye", "mouse", "fare!", "kulaklık", "airpods", "şarj", "kablo", "adaptör",
            "powerbank", "batarya", "pil!", "akıllı saat", "apple watch", "yazıcı", "printer",
            "kartuş", "toner", "kamera", "tv!", "televizyon", "playstation", "konsol", "samsung",
            "xiaomi", "teknosa", "mediamarkt", "media markt", "vatan bilgisayar", "itopya", "gürgençler",
            // English
            "phone", "monitor", "headphones", "charger", "cable", "console", "steam", "apple", "best buy",
            "amazon", "keyboard", "camera", "computer", "pc", "desktop", "imac", "mac", "webcam",
            "microphone", "speaker", "router", "ssd", "hard drive", "software", "app",
            // NB / SV / DA / DE
            "mobiltelefon", "handy", "fernseher", "fjernsyn", "tv-apparat", "datamaskin", "dator", "skjerm", "skärm", "skærm", "bildschirm", "hodetelefoner", "hörlurar", "høretelefoner", "kopfhörer", "lader!", "laddare", "oplader", "ladegerät", "elkjøp", "elgiganten", "komplett", "netonnet", "proshop", "saturn", "cyberport", "notebooksbilliger",
        ]),
        // 13. ALIŞVERİŞ: GİYİM, KİŞİSEL BAKIM, EV, EVCİL HAYVAN — SHOPPING
        CategoryRule(category: .shopping, keywords: [
            "n11", "çiçeksepeti", "ikea", "koçtaş", "bauhaus", "decathlon",
            "zara", "bershka", "pull and bear", "pull&bear", "massimo dutti", "stradivarius", "mango",
            "h&m", "hm!", "mavi!", "koton", "lcw", "lc waikiki", "defacto", "boyner", "beymen", "vakko",
            "nike", "adidas", "puma", "skechers", "new balance", "camper",
            "ayakkabı", "bot!", "gömlek", "pantolon", "tişört", "ceket", "mont", "kazak", "elbise",
            "etek", "çanta", "kıyafet", "giyim", "terzi", "kuru temizleme",
            "gratis", "watsons", "rossmann", "sephora", "kozmetik", "makyaj", "fondöten", "ruj",
            "maskara", "parfüm", "krem", "şampuan",
            "berber", "kuaför", "tıraş", "cilt bakımı",
            "mama", "kedi maması", "köpek maması", "kedi kumu", "petshop",
            // English
            "clothing", "clothes", "shoes", "barber", "haircut", "pet!", "pet food", "petco", "uniqlo",
            // NB / SV / DA / DE
            "klær", "kläder", "tøj", "kleidung", "sko!", "skor", "schuhe", "jakke", "jacka", "jacke", "bukse", "byxor", "bukser", "genser", "tröja", "frisør", "frisör", "friseur", "zalando", "boozt", "cubus", "kappahl", "lindex", "clas ohlson", "jula", "biltema", "normal!", "matas", "åhléns", "xxl!", "intersport", "jysk", "jernia", "rusta", "douglas", "hundefôr", "kattmat", "hundefoder", "tierfutter", "fressnapf", "dyrebutikk", "kosmetikk", "kosmetik", "sminke", "smink", "parfyme", "parfym", "parfume",
        ]),
    ]
}

// MARK: - Akıllı kategori eşleştirici

/// Token (kelime) tabanlı eşleştirici; `.contains()` alt-dize tuzaklarını önler.
///
/// • Metin ve anahtar kelime aynı biçimde normalize edilir, harf/rakam dışı karakterlerden bölünür.
/// • Tek kelime: tam eşleşme ya da (≥4 harfli köklerde) çekim eki için önek eşleşmesi.
///   "taksi" → "taksi", "taksiye" ✓ — "taksit" ✗ · "rent" ≠ "different" · "fon" ≠ "fondöten"
/// • Çok kelime ("ev kirası", "whole foods"): ardışık kelimeler; yalnızca son kelimeye ek izni.
/// • Sonu "!" ile biten anahtar kelime yalnızca tam kelime olarak eşleşir.
/// • "=" ile başlayan anahtar kelime aksan korunarak (normalize edilmeden) eşleşir: "=maç" "Mac"e uymaz.
enum SmartCategoryMatcher {

    /// Önek eşleşmesinin bilinçli olarak kapalı olduğu kökler: kök → yasaklı önekler.
    static let blockedPrefixes: [String: [String]] = [
        "taksi": ["taksit"],            // taksit ödemesi ≠ taksi
        "kira": ["kiral"],              // kiralama, kiralık ≠ ev kirası
        "tren": ["trend"],              // Trendyol ≠ tren
        "metro": ["metrop"],            // Metropol AVM ≠ metro
        "euro": ["europ"],              // Europcar ≠ döviz
        "mont": ["montaj"],             // montaj ≠ giyim
        "pazar": ["pazarl", "pazart"],  // pazarlama, pazartesi ≠ pazar alışverişi
        "vale": ["valen"],              // Valentino ≠ vale
        "frank": ["frankf"],            // Frankfurt ≠ İsviçre frangı
        "rent": ["rental"],             // car rental ayrı kuralda
        "train": ["trainer"],           // personal trainer ≠ tren
        "apple": ["applebee"],          // Applebee's ≠ Apple
        "water": ["waterm"],            // watermelon ≠ su faturası
        "stock": ["stocking"],          // stockings ≠ hisse
        "gold": ["golden"],             // Golden Krust ≠ altın
        "match": ["matcha"],            // matcha latte ≠ maç
    ]

    static func tokens(_ normalized: String) -> [String] {
        normalized.split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// Ham metin için kolaylık sürümü.
    static func matches(_ text: String, keywords: [String]) -> Bool {
        matches(tokens: tokens(text.kurusNormalized), keywords: keywords)
    }

    static func matches(tokens words: [String], keywords: [String], accentTokens: [String] = []) -> Bool {
        keywords.contains { keyword in
            keyword.hasPrefix("=")
                ? matches(tokens: accentTokens, keyword: String(keyword.dropFirst()), normalize: false)
                : matches(tokens: words, keyword: keyword)
        }
    }

    static func matches(tokens words: [String], keyword: String, normalize: Bool = true) -> Bool {
        let exact = keyword.hasSuffix("!")
        let body = exact ? String(keyword.dropLast()) : keyword
        let parts = tokens(normalize ? body.kurusNormalized : body.lowercased())
        guard !parts.isEmpty, words.count >= parts.count else { return false }

        for start in 0...(words.count - parts.count) {
            var matched = true
            for (offset, part) in parts.enumerated() {
                let word = words[start + offset]
                let isLast = offset == parts.count - 1
                let ok = (isLast && !exact) ? wordMatches(word, stem: part) : word == part
                if !ok {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
    }

    /// Tam kelime ya da ≥4 harfli kök için önek (çekim eki) eşleşmesi.
    static func wordMatches(_ word: String, stem: String) -> Bool {
        if word == stem { return true }
        guard stem.count >= 4, word.hasPrefix(stem) else { return false }
        return !(blockedPrefixes[stem] ?? []).contains { word.hasPrefix($0) }
    }
}

// MARK: - Metin yardımcıları

extension String {
    /// Dil duyarlı normalize: küçük harf, aksansız ("Türk Telekom" → "turk telekom", "MIGROS" → "migros").
    var kurusNormalized: String {
        self.replacingOccurrences(of: "ı", with: "i")
            .replacingOccurrences(of: "İ", with: "i")
            .replacingOccurrences(of: "I", with: "i")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Harf/rakam sınırlarına saygılı kelime araması (normalize metinde).
    func containsWord(_ word: String, prefixOnly: Bool = false) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: word)
        // \b kelime sınırı: anahtar kelime ancak bir kelimenin BAŞINDA eşleşir.
        // prefixOnly=false ise kelimenin tamamı eşleşmelidir.
        let pattern = "\\b" + escaped + (prefixOnly ? "" : "\\b")
        return range(of: pattern, options: .regularExpression) != nil
    }

    /// İlk harfi cihaz diline göre büyütür (tr: "istanbul" → "İstanbul", en: "ikea" → "Ikea").
    /// İlk kelimede zaten büyük harf varsa ("iPad", "iPhone", "eBay") dokunmaz.
    var capitalizedFirstTR: String {
        guard let first, first.isLowercase else { return self }
        let firstWord = prefix { !$0.isWhitespace }
        if firstWord.contains(where: \.isUppercase) { return self }
        return String(first).uppercased(with: .current) + dropFirst()
    }
}
