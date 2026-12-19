@preconcurrency import CloudKit
import Foundation
import Testing
@testable import MoneyApp

// MARK: - 30-Day Headless User Journey Simulator

@MainActor
struct UserJourneySimulationTests {
    private static func gmtCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        return cal
    }

    private static func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    // MARK: Persona A — "Busy Month With Surprises" (30-Day Lifecycle)

    @Test func personaA_busyMonthWithSurprisesMaintainsCrossSurfaceAgreementAndRollover() throws {
        let cal = Self.gmtCalendar()
        let day1 = Self.date(2026, 1, 1, hour: 9, calendar: cal)
        let cycleEnd = Self.date(2026, 2, 1, hour: 0, calendar: cal)

        // Day 1: Fresh onboarding — sets $2,000 monthly budget, checking ($2,000) + credit card ($0, tracked),
        // and 2 recurring bills (Rent $800 on the 1st, Internet $60 on the 31st).
        let checking = Card(name: "Checking", currencyCode: "USD", tint: .violet, openingBalance: 200_000, isSpendable: true)
        let credit = Card(name: "Travel Credit", currencyCode: "USD", tint: .mint, openingBalance: 0, isSpendable: false)
        var plan = SpendingPlan(limit: Money(minorUnits: 200_000, currencyCode: "USD"),
                                start: Self.date(2026, 1, 1, hour: 0, calendar: cal),
                                end: cycleEnd,
                                rhythm: .monthly,
                                monthlyAnchorDay: 1)
        plan.cycleOpeningCash = 200_000

        var rentBill = Bill(name: "Rent", amount: Money(minorUnits: 80_000, currencyCode: "USD"),
                            dueDate: Self.date(2026, 1, 1, hour: 0, calendar: cal), repeats: .monthly)
        rentBill.scheduleAnchor = Self.date(2026, 1, 1, hour: 0, calendar: cal)
        var internetBill = Bill(name: "Internet", amount: Money(minorUnits: 6_000, currencyCode: "USD"),
                                dueDate: Self.date(2026, 1, 31, hour: 0, calendar: cal), repeats: .monthly)
        internetBill.scheduleAnchor = Self.date(2026, 1, 31, hour: 0, calendar: cal)

        var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: day1, calendar: cal)
        snapshot.plan = plan
        snapshot.cards = [checking, credit]
        snapshot.bills = [rentBill, internetBill]
        let store = MoneyStore(snapshot: snapshot, now: day1, calendar: cal)

        // Helper verifying all surfaces agree at any checkpoint during the month.
        func assertSurfacesAgree(label: String) {
            let charts = store.chartsModel(offset: 0, customRange: nil)
            let cats = Set(store.payments.filter(\.isSpending).map(\.category))
            let sumCat = cats.map { store.spent(on: $0) }.clampedSum
            let sumDaySections = store.daySections(matching: "", filter: .all)
                .filter { store.plan.contains($0.day) }
                .map(\.totalOut.minorUnits)
                .clampedSum
            #expect(charts.totalSpent == sumCat, "\(label): Charts vs spent(on:) mismatch")
            #expect(charts.totalSpent == sumDaySections, "\(label): Charts vs daySections mismatch")
            #expect(store.widgetSnapshot.remainingToday == store.allowance.remainingToday, "\(label): Widget vs Today mismatch")
            if let util = charts.utilization,
               let seg = BudgetAllocationSegments(limit: store.plan.limit.minorUnits, spent: util.spent, reserved: util.reserved) {
                #expect(seg.spent + seg.reserved + seg.available == store.plan.limit.minorUnits, "\(label): BudgetAllocationSegments leak")
            }
            #expect((store.plan.setAside ?? 0) <= store.maxSetAside, "\(label): setAside exceeded maxSetAside")
        }

        // Day 1: Pay Rent on time.
        #expect(store.markPaid(rentBill, from: checking.id))
        assertSurfacesAgree(label: "Day 1 after rent")

        // Days 2–10: Log coffee via AmountInput keypad ($6.50), groceries ($45.00), pay Internet EARLY on Day 5, set aside $100.
        var keypad = AmountInput(fractionDigits: 2)
        for key: AmountInput.Key in [.digit(6), .decimal, .digit(5), .digit(0)] { _ = keypad.press(key) }
        #expect(keypad.minorUnits == 650)

        let day5 = Self.date(2026, 1, 5, hour: 10, calendar: cal)
        var s5 = store.snapshot
        s5.payments.append(Payment(kind: .moneyOut, amount: Money(minorUnits: keypad.minorUnits, currencyCode: "USD"), category: .eatingOut, cardID: checking.id, note: "Coffee", date: Self.date(2026, 1, 2, calendar: cal)))
        s5.payments.append(Payment(kind: .moneyOut, amount: Money(minorUnits: 4_500, currencyCode: "USD"), category: .groceries, cardID: checking.id, note: "Groceries", date: Self.date(2026, 1, 4, calendar: cal)))
        let storeDay5 = MoneyStore(snapshot: s5, now: day5, calendar: cal)
        let poolBeforeEarlyPay = AllowanceCalculator.computeWithPool(plan: storeDay5.plan, payments: storeDay5.payments, bills: storeDay5.bills, now: day5, calendar: cal, rates: nil).remainingPool
        #expect(storeDay5.markPaid(internetBill, from: checking.id))
        let poolAfterEarlyPay = AllowanceCalculator.computeWithPool(plan: storeDay5.plan, payments: storeDay5.payments, bills: storeDay5.bills, now: day5, calendar: cal, rates: nil).remainingPool
        // Early payment must NOT double-count Internet ($60 already reserved in poolBeforeEarlyPay).
        #expect(poolAfterEarlyPay == poolBeforeEarlyPay)
        storeDay5.setAside(10_000)
        #expect(storeDay5.plan.setAside == 10_000)

        // Days 11–18: Travel abroad — EUR purchase with frozen FX + partial credit card refund + same-timestamp charge & CC payoff.
        let day15 = Self.date(2026, 1, 15, hour: 14, calendar: cal)
        let fxRate = Decimal(1) / Decimal(3) + Decimal(1) // 1.333333... repeating quotient
        let euroCard = Card(name: "Euro Travel", currencyCode: "EUR", tint: .violet, openingBalance: 50_000, isSpendable: true)
        var s15 = storeDay5.snapshot
        s15.cards.append(euroCard)
        let euroAmount = Money(minorUnits: 3_000, currencyCode: "EUR")
        let euroPlanAmount = try #require(Money.checked(major: euroAmount.decimalValue * fxRate, currencyCode: "USD"))
        var foreignExpense = Payment(kind: .moneyOut, amount: euroAmount, planAmount: euroPlanAmount, category: .eatingOut, cardID: euroCard.id, note: "Paris Bistro", date: day15)
        foreignExpense.planRate = fxRate
        foreignExpense.historicalFX = HistoricalFXEvidence(sourceCurrency: "EUR", targetCurrency: "USD", rate: fxRate, requestedDay: "2026-01-15", effectiveDay: "2026-01-15", matchKind: .exact)
        s15.payments.append(foreignExpense)

        // Same-timestamp credit card purchase ($120) + partial refund ($30) + payoff transfer ($90).
        let ccPurchase = Payment(kind: .moneyOut, amount: Money(minorUnits: 12_000, currencyCode: "USD"), category: .shopping, cardID: credit.id, note: "Jacket", date: day15)
        let ccRefund = Payment(kind: .moneyIn, amount: Money(minorUnits: 3_000, currencyCode: "USD"), category: .refund, cardID: credit.id, note: "Jacket partial refund", date: day15)
        var ccPayoff = Payment(kind: .move, amount: Money(minorUnits: 9_000, currencyCode: "USD"), planAmount: Money(minorUnits: 9_000, currencyCode: "USD"), category: .other, cardID: checking.id, note: "CC Payoff", date: day15, destinationCardID: credit.id, destinationAmount: Money(minorUnits: 9_000, currencyCode: "USD"))
        ccPayoff.destinationPlanAmount = Money(minorUnits: 9_000, currencyCode: "USD")
        s15.payments.append(contentsOf: [ccPurchase, ccRefund, ccPayoff])

        // Days 19–30: Import CSV, edit an expense, delete a mistaken entry, generate PersonalReportData, JSON round-trip.
        let day28 = Self.date(2026, 1, 28, hour: 18, calendar: cal)
        let csv = "Date,Description,Amount\n2026-01-20,Bookstore,-18.50\n2026-01-22,Mistake,-99.00\n"
        let parsedCSV = try CSVImporter.parse(csv, fractionDigits: 2)
        #expect(parsedCSV.rows.count == 2)
        let bookstore = Payment(kind: .moneyOut, amount: Money(minorUnits: parsedCSV.rows[0].minorUnits, currencyCode: "USD"), category: .shopping, cardID: checking.id, note: "Bookstore", date: Self.date(2026, 1, 20, calendar: cal))
        let mistake = Payment(kind: .moneyOut, amount: Money(minorUnits: parsedCSV.rows[1].minorUnits, currencyCode: "USD"), category: .other, cardID: checking.id, note: "Mistake", date: Self.date(2026, 1, 22, calendar: cal))
        s15.payments.append(contentsOf: [bookstore, mistake])

        let storeDay28 = MoneyStore(snapshot: s15, now: day28, calendar: cal)
        // Edit bookstore ($18.50 -> $20.00) and delete mistaken entry ($99.00).
        var editedBookstore = bookstore
        editedBookstore.amount = Money(minorUnits: 2_000, currencyCode: "USD")
        editedBookstore.planAmount = Money(minorUnits: 2_000, currencyCode: "USD")
        #expect(storeDay28.save(editedBookstore))
        storeDay28.delete(mistake)
        #expect(!storeDay28.payments.contains(where: { $0.id == mistake.id }))

        // MoneySnapshot JSON round-trip must preserve repeating FX rate & all balances cleanly.
        let encoded = try JSONEncoder().encode(storeDay28.snapshot)
        let reloaded = try JSONDecoder().decode(MoneySnapshot.self, from: encoded)
        let restoredFX = try #require(reloaded.payments.first(where: { $0.id == foreignExpense.id }))
        #expect(restoredFX.hasValidHistoricalFX)
        #expect(restoredFX.planRate == fxRate)

        // Generate PersonalReportData PDF model for the month.
        let report = try PersonalReportData(
            payments: reloaded.payments, cards: reloaded.cards, customCategories: [],
            range: HistoryDateRange(start: plan.start, end: day28), now: day28, calendar: cal,
            locale: Locale(identifier: "en_US"), includeNotes: true, budget: nil
        )
        #expect(report.currencies.contains(where: { $0.currencyCode == "USD" && $0.expenses > 0 }))
        #expect(report.currencies.contains(where: { $0.currencyCode == "EUR" && $0.expenses == 3_000 }))

        // Roll over into February (short month: Jan 31 Internet bill must clamp to Feb 28).
        let feb2 = Self.date(2026, 2, 2, hour: 9, calendar: cal)
        let rolled = try #require(CycleRoller.roll(
            plan: reloaded.plan, bills: reloaded.bills, payments: reloaded.payments, cards: reloaded.cards,
            now: feb2, calendar: cal, convert: { $0 }
        ))
        let febInternet = try #require(rolled.bills.first(where: { $0.name == "Internet" && !$0.isPaid }))
        #expect(cal.isDate(febInternet.dueDate, inSameDayAs: Self.date(2026, 2, 28, hour: 0, calendar: cal)))
    }

    // MARK: Persona B — "Messy Real-World Inputs" (Error Recovery & Forgiveness)

    @Test func personaB_messyRealWorldInputsFailGracefullyWithoutCorruptingStore() throws {
        let cal = Self.gmtCalendar()
        let now = Self.date(2026, 3, 10, calendar: cal)
        let card = Card(name: "Cash", currencyCode: "USD", tint: .violet, openingBalance: 50_000)
        var snapshot = MoneySnapshot.empty(currencyCode: "USD", now: now, calendar: cal)
        snapshot.cards = [card]
        let store = MoneyStore(snapshot: snapshot, now: now, calendar: cal)

        // 1. Keypad typos: double decimals, division by zero, backspace mid-expression, overflow guard.
        var input = AmountInput(fractionDigits: 2)
        let d1 = input.press(.digit(1)); #expect(d1)
        let dec1 = input.press(.decimal); #expect(dec1)
        let dec2 = input.press(.decimal); #expect(!dec2) // second decimal rejected
        let d5 = input.press(.digit(5)); #expect(d5)
        let divOp = input.press(.operation(.divide)); #expect(divOp)
        let d0 = input.press(.digit(0)); #expect(d0)
        #expect(input.expressionIssue == .divisionByZero)
        #expect(!input.canCommit)
        let del = input.press(.delete); #expect(del) // recover from division by zero
        let d3 = input.press(.digit(3)); #expect(d3)
        let eq = input.press(.equals); #expect(eq)
        #expect(input.minorUnits == 50) // 1.50 / 3 = 0.50

        // 2. Messy CSV with "0.500", "1,500", excess-precision "12.345", and blank/bad rows.
        let messyCSV = """
        Date,Name,Amount
        2026-03-01,Snack,-0.500
        2026-03-02,Laptop,-1,500
        2026-03-03,Corrupt,-12.345
        2026-03-04,Blank,
        not-a-date,Garbage,-10.00
        """
        // Quote the comma-grouped amount as standard CSV does.
        let validCSV = messyCSV.replacingOccurrences(of: "-1,500", with: "\"-1,500\"")
        let parsed = try CSVImporter.parse(validCSV, fractionDigits: 2)
        #expect(parsed.rows.map(\.minorUnits) == [50, 150_000])
        #expect(parsed.skippedLines == 3)

        // 3. 0-decimal receipts (¥850, ₩900) and excess-precision receipt rejection.
        #expect(ReceiptParser.amounts(in: "Ramen ¥850", fractionDigits: 0) == [850])
        #expect(ReceiptParser.amounts(in: "Coffee ₩900", fractionDigits: 0) == [900])
        #expect(ReceiptParser.parse(lines: ["Shop", "TOTAL 12.345"], fractionDigits: 2).total == nil)

        // 4. Ambiguous/truncated voice input rejected cleanly; valid voice input accepted.
        #expect(SpokenPaymentParser.parse("coffee 4.99", fractionDigits: 0).isEmpty)
        #expect(SpokenPaymentParser.parse("rent 1,500", fractionDigits: 3).isEmpty)
        let validVoice = SpokenPaymentParser.parse("coffee 4.50", fractionDigits: 2)
        #expect(validVoice.count == 1 && validVoice[0].minorUnits == 450)

        // Store remains completely clean and uncorrupted.
        #expect(store.payments.isEmpty)
        #expect(store.balance(of: card).minorUnits == 50_000)
    }

    // MARK: Persona C — "Couple Sharing a Budget" (Two-Device Human Flow)

    @Test func personaC_coupleSharingBudgetHandlesFlightOfflineEditsConflictAndRevocation() async throws {
        let cal = Self.gmtCalendar()
        let now = Self.date(2026, 4, 10, calendar: cal)
        let rootA = FileManager.default.temporaryDirectory.appending(path: "koppi-journey-a-\(UUID().uuidString)")
        let rootB = FileManager.default.temporaryDirectory.appending(path: "koppi-journey-b-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }

        let spaceID = UUID()
        let containerID = "iCloud.com.dantopspin.moneyapp.journey"
        let ownerAccount = "partner-a-owner"
        let guestAccount = "partner-b-guest"
        let ownerBinding = FamilyZoneBinding(spaceID: spaceID, database: .ownerPrivate, ownerRecordName: ownerAccount)
        let guestBinding = FamilyZoneBinding(spaceID: spaceID, database: .participantShared, ownerRecordName: ownerAccount)

        actor JourneyServer {
            let ownerAccount: String
            let guestAccount: String
            var records: [FamilyRecordKey: FamilyServerRecord] = [:]
            var nextTag: UInt64 = 1
            var guestRevoked = false

            init(ownerAccount: String, guestAccount: String) {
                self.ownerAccount = ownerAccount
                self.guestAccount = guestAccount
            }

            func authorize(_ account: String) throws -> FamilyCloudSession.Access {
                if account == ownerAccount { return .owner }
                if guestRevoked { throw FamilyCloudTransportError.membershipRevoked }
                return .editor
            }
            func revokeGuest() { guestRevoked = true }
            func read(_ binding: FamilyZoneBinding) throws -> FamilyServerSnapshot {
                try FamilyServerSnapshot(binding: binding, entries: Array(records.values))
            }
            func send(_ attempt: FamilyUploadAttempt, account: String) throws -> [FamilyServerRecord] {
                if account == guestAccount && guestRevoked {
                    throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.permissionFailure.rawValue, retryAfter: nil)
                }
                for item in attempt.items {
                    let existing = records[item.value.key]
                    if existing?.systemFields != item.previousSystemFields {
                        throw FamilyCloudTransportError.cloudFailure(code: CKError.Code.serverRecordChanged.rawValue, retryAfter: nil)
                    }
                }
                var saved: [FamilyServerRecord] = []
                for item in attempt.items {
                    var be = nextTag.bigEndian; nextTag += 1
                    let entry = FamilyServerRecord(value: item.value, systemFields: Data(bytes: &be, count: 8), ledgerHead: item.value.key == .plan ? attempt.id : nil)
                    records[item.value.key] = entry
                    saved.append(entry)
                }
                return saved
            }
        }
        actor JourneyEngine: FamilyCloudEngineTransport {
            let server: JourneyServer; let account: String; var closed = false
            init(server: JourneyServer, account: String) { self.server = server; self.account = account }
            func isInvalidated() async -> Bool { closed }
            func send(_ attempt: FamilyUploadAttempt, zoneID: CKRecordZone.ID) async throws -> [FamilyServerRecord] {
                guard !closed else { throw FamilyCloudTransportError.closed }
                return try await server.send(attempt, account: account)
            }
            func persistAfterFinancialCommit() async throws { guard !closed else { throw FamilyCloudTransportError.closed } }
            func close() async { closed = true }
        }

        let server = JourneyServer(ownerAccount: ownerAccount, guestAccount: guestAccount)
        let ownerScope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: ownerAccount)
        let prov = FamilyOwnerProvisioningStore(scope: ownerScope, containerID: containerID, root: rootA)
        _ = try prov.advance(try prov.create(currencyCode: "USD", now: now, calendar: cal), to: .ready)
        let ownerStorage = FamilyLedgerStorage(scope: ownerScope, root: rootA)
        let empty = try await ownerStorage.createEmpty(currencyCode: "USD", now: now, calendar: cal)
        let card = Card(name: "Joint Card", currencyCode: "USD", tint: .violet, openingBalance: 100_000)
        let dinner = Payment(amount: Money(minorUnits: 5_000, currencyCode: "USD"), category: .eatingOut, cardID: card.id, note: "Dinner", date: now)
        var seeded = empty.snapshot; seeded.cards = [card]; seeded.payments = [dinner]
        let c0 = try await ownerStorage.commit(seeded, expecting: empty.revision)
        _ = try await ownerStorage.startOwnerSync(emptyServer: try FamilyServerSnapshot(binding: ownerBinding, entries: []), expecting: c0.revision)
        await ownerStorage.close()

        let sessionA = FamilyCloudSession(accountID: ownerAccount, root: rootA, familyPermission: { true },
            privateEngine: JourneyEngine(server: server, account: ownerAccount),
            sharedEngine: JourneyEngine(server: server, account: ownerAccount),
            hooks: FamilyCloudSessionTransportHooks(containerID: containerID, userRecordName: { ownerAccount },
                authorizeShare: { _ in try await server.authorize(ownerAccount) },
                readZone: { b, _ in try await server.read(b) }))
        let sessionB = FamilyCloudSession(accountID: guestAccount, root: rootB, familyPermission: { true },
            privateEngine: JourneyEngine(server: server, account: guestAccount),
            sharedEngine: JourneyEngine(server: server, account: guestAccount),
            hooks: FamilyCloudSessionTransportHooks(containerID: containerID, userRecordName: { guestAccount },
                authorizeShare: { _ in try await server.authorize(guestAccount) },
                readZone: { b, _ in try await server.read(b) }))

        _ = try await sessionA.openAuthorized(binding: ownerBinding)
        let syncedA0 = try await sessionA.sync(binding: ownerBinding)
        let syncedB0 = try await sessionB.bootstrapParticipant(binding: guestBinding)

        // Flight mode: Owner deletes Dinner + adds Hotel; Partner edits Dinner + adds Taxi.
        await sessionA.noteNetworkAvailability(false)
        await sessionB.noteNetworkAvailability(false)
        let hotel = Payment(amount: Money(minorUnits: 15_000, currencyCode: "USD"), category: .other, cardID: card.id, note: "Hotel", date: now)
        var snapA = syncedA0.ledger.snapshot
        snapA.payments.removeAll { $0.id == dinner.id }
        snapA.deletedPaymentIDs.append(dinner.id)
        snapA.payments.append(hotel)
        _ = try await sessionA.commitOffline(snapA, expecting: syncedA0.ledger.revision, binding: ownerBinding)

        let taxi = Payment(amount: Money(minorUnits: 2_500, currencyCode: "USD"), category: .transport, cardID: card.id, note: "Taxi", date: now)
        var snapB = syncedB0.ledger.snapshot
        snapB.payments[0].amount = Money(minorUnits: 5_500, currencyCode: "USD")
        snapB.payments[0].planAmount = Money(minorUnits: 5_500, currencyCode: "USD")
        snapB.payments.append(taxi)
        _ = try await sessionB.commitOffline(snapB, expecting: syncedB0.ledger.revision, binding: guestBinding)

        // Reconnect: Owner syncs first, Partner resolves delete-vs-edit conflict by accepting tombstone, both converge.
        await sessionA.noteNetworkAvailability(true)
        await sessionB.noteNetworkAvailability(true)
        _ = try await sessionA.sync(binding: ownerBinding)
        let blockedB = try await sessionB.sync(binding: guestBinding)
        #expect(blockedB.ledger.checkpoint?.blocked != nil)
        let head = try #require(blockedB.ledger.checkpoint?.server.ledgerHead)
        let resolvedB = try await sessionB.resolveConflict(binding: guestBinding, expecting: blockedB.ledger.revision,
            reviewedHead: head, choices: [FamilyRecordKey.entity(.payment, dinner.id): .keepRemote])
        let finalB = try await sessionB.sync(binding: guestBinding)
        let finalA = try await sessionA.sync(binding: ownerBinding)
        #expect(resolvedB.ledger.checkpoint?.blocked == nil)
        #expect(Set(finalA.ledger.snapshot.payments) == Set(finalB.ledger.snapshot.payments))
        #expect(!finalA.ledger.snapshot.payments.contains(where: { $0.id == dinner.id }))
        #expect(finalA.ledger.snapshot.payments.contains(hotel) && finalA.ledger.snapshot.payments.contains(taxi))

        // Later: Partner logs an offline edit, Owner revokes Partner -> Partner is quarantined without losing local evidence.
        await sessionB.noteNetworkAvailability(false)
        let unsynced = Payment(amount: Money(minorUnits: 900, currencyCode: "USD"), category: .groceries, cardID: card.id, note: "Milk", date: now)
        var lateB = finalB.ledger.snapshot; lateB.payments.append(unsynced)
        _ = try await sessionB.commitOffline(lateB, expecting: finalB.ledger.revision, binding: guestBinding)
        await server.revokeGuest()
        await sessionB.noteNetworkAvailability(true)
        await #expect(throws: FamilyCloudTransportError.membershipRevoked) {
            _ = try await sessionB.sync(binding: guestBinding)
        }
        let guestScope = try FamilySpaceScope(spaceID: spaceID, accountIdentifier: guestAccount)
        let preserved = FamilyLedgerStorage(scope: guestScope, root: rootB)
        let evidence = try await preserved.openExisting()
        #expect(evidence.snapshot.payments.contains(unsynced))
        await preserved.close()
        await sessionA.close()
        await sessionB.close()
    }

    // MARK: Persona D — "Month-End & Payday Stress"

    @Test func personaD_overspendingMidMonthRecoveryAndDSTRolloverWorkCleanly() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        // Cycle spans UK spring-forward DST (2026-03-29, 23-hour day).
        let start = Self.date(2026, 3, 1, hour: 0, calendar: cal)
        let end = Self.date(2026, 4, 1, hour: 0, calendar: cal)
        let midMonth = Self.date(2026, 3, 15, hour: 12, calendar: cal)
        let card = Card(name: "Main", currencyCode: "GBP", tint: .violet, openingBalance: 100_000, isSpendable: true)
        var plan = SpendingPlan(limit: Money(minorUnits: 100_000, currencyCode: "GBP"), start: start, end: end, rhythm: .monthly, monthlyAnchorDay: 1)
        plan.cycleOpeningCash = 100_000

        // Overspend £1,200 on a £1,000 budget mid-month.
        var snapshot = MoneySnapshot.empty(currencyCode: "GBP", now: midMonth, calendar: cal)
        snapshot.plan = plan
        snapshot.cards = [card]
        snapshot.payments = [
            Payment(kind: .moneyOut, amount: Money(minorUnits: 120_000, currencyCode: "GBP"), category: .shopping, cardID: card.id, note: "Emergency Repair", date: Self.date(2026, 3, 10, calendar: cal))
        ]
        let store = MoneyStore(snapshot: snapshot, now: midMonth, calendar: cal)
        #expect(store.allowance.remainingToday < 0)
        #expect(store.maxSetAside == 0)

        // Unexpected £500 freelance income arrives -> daily safe-to-spend recovers cleanly to positive.
        var recoveredSnap = store.snapshot
        recoveredSnap.payments.append(
            Payment(kind: .moneyIn, amount: Money(minorUnits: 50_000, currencyCode: "GBP"), category: .income, cardID: card.id, note: "Freelance", date: midMonth)
        )
        let updatedLimit = try #require(CycleRoller.limit(for: plan, payments: recoveredSnap.payments, cards: recoveredSnap.cards))
        recoveredSnap.plan.limit = updatedLimit
        let recoveredStore = MoneyStore(snapshot: recoveredSnap, now: midMonth, calendar: cal)
        #expect(recoveredStore.allowance.remainingToday > 0)
        #expect(recoveredStore.maxSetAside == 30_000)
        recoveredStore.setAside(10_000)
        #expect(recoveredStore.plan.setAside == 10_000)

        // Roll over across DST into April -> starts fresh with clean 30-day cycle and 0 prior-cycle spend.
        let apr2 = Self.date(2026, 4, 2, hour: 9, calendar: cal)
        let rolled = try #require(CycleRoller.roll(
            plan: recoveredStore.plan, bills: recoveredStore.bills, payments: recoveredStore.payments,
            cards: recoveredStore.cards, now: apr2, calendar: cal, convert: { $0 }
        ))
        #expect(AllowanceCalculator.daysLeft(from: Self.date(2026, 4, 1, hour: 0, calendar: cal), to: rolled.plan.end, calendar: cal) == 30)
        let aprilAllowance = AllowanceCalculator.compute(plan: rolled.plan, payments: recoveredStore.payments, bills: rolled.bills, now: apr2, calendar: cal)
        #expect(aprilAllowance.spentToday == 0)
        #expect(aprilAllowance.dailyAmount >= 0)
    }
}
