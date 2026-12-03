import Foundation

public struct PositionView: Identifiable, Sendable {
    public var id: Int64 { position.id }
    public var position: Position
    public var quote: Quote?
    public var value: Double?
    public var todayPnl: Double?
    /// 场外基金前一日净值对应的收益；只展示，不计入组合今日盈亏。
    public var previousPnl: Double?
    public var previousPnlDate: String?
    public var totalPnl: Double?
    /// 占总资产（持仓市值 + 现金）的比例；无行情时为 nil。
    public var weight: Double?
    public var nextLevel: PlanLevel?
    public var isStopActive: Bool
    /// 港股按 HKD 计价；组合合计按此汇率折算成 CNY。
    public var fxRate: Double
    /// 折算成人民币的市值；A股/基金等于 value。
    public var valueCNY: Double?

    public init(position: Position, quote: Quote?, value: Double?,
                todayPnl: Double?, totalPnl: Double?, weight: Double?,
                nextLevel: PlanLevel?, isStopActive: Bool,
                fxRate: Double = 1, valueCNY: Double? = nil,
                previousPnl: Double? = nil, previousPnlDate: String? = nil) {
        self.position = position
        self.quote = quote
        self.value = value
        self.todayPnl = todayPnl
        self.previousPnl = previousPnl
        self.previousPnlDate = previousPnlDate
        self.totalPnl = totalPnl
        self.weight = weight
        self.nextLevel = nextLevel
        self.isStopActive = isStopActive
        self.fxRate = fxRate
        self.valueCNY = valueCNY
    }

    public var price: Double? { quote?.price }

    /// 未实现收益率（百分点）。无行情或成本为 0 时为 nil。
    public var returnPct: Double? {
        guard let totalPnl, position.costValue > 0 else { return nil }
        return totalPnl / position.costValue * 100
    }
}

public struct Portfolio: Sendable {
    public var views: [PositionView]
    public var totalValue: Double
    public var totalCost: Double
    public var totalPnl: Double?
    public var todayPnl: Double?
    public var hasCompleteValuation: Bool
    /// 现金余额（CNY），计入总资产和仓位分母，不计入盈亏。
    public var cash: Double = 0
    /// 持仓市值 + 现金。
    public var totalAssets: Double { totalValue + cash }
    /// 现金占总资产的比例（0...1）；总资产为 0 时为 nil。
    public var cashWeight: Double? {
        totalAssets > 0 ? cash / totalAssets : nil
    }
}

public enum PortfolioBuilder {
    public static func build(positions: [Position], plans: [Int64: Plan],
                             quotes: [String: Quote], executed: [Int64: Set<String>],
                             hkdRate: Double = 1, cash: Double = 0) -> Portfolio {
        let safeCash = cash.isFinite && cash > 0 ? cash : 0
        var views = positions.map { p in
            let quote = quotes[p.quoteCode]
            let rate = p.market == .hk ? max(0.01, hkdRate) : 1
            let value = quote.map { $0.valuationPrice * p.quantity }
            let valueCNY = value.map { $0 * rate }
            // 基金一天一个净值：今天还没出净值时，这段涨跌属于上一交易日，不计入今日盈亏。
            let today = quote.map { q -> Double in
                if p.source == .fund, !MarketHours.isToday(q.time) { return 0 }
                return (q.valuationPrice - q.prevValuationPrice) * p.quantity
            }
            // 前一日净值已经公布但今天还没更新：展示上一净值日的收益，但不计入今日盈亏。
            let previous: Double? = quote.flatMap { q in
                guard p.source == .fund, !MarketHours.isToday(q.time) else { return nil }
                return (q.valuationPrice - q.prevValuationPrice) * p.quantity
            }
            let previousDate = previous == nil ? nil : quote.map { String($0.time.prefix(10)) }
            let total = quote.map { ($0.valuationPrice - p.avgCost) * p.quantity }
            let plan = plans[p.id]
            let done = executed[p.id] ?? []
            let stops = plan?.levels.filter { $0.kind == .stop } ?? []
            let stop = quote.flatMap { q in
                stops.filter { q.price >= $0.price }.min { $0.price < $1.price }
            }
            // 停止买入档生效后，不再把买入档当作「下一档」。
            let next = quote.flatMap {
                nextLevel(plan: plan, price: $0.price, done: done, buyBlocked: stop != nil)
            }
            return PositionView(position: p, quote: quote, value: value,
                                todayPnl: today, totalPnl: total, weight: nil,
                                nextLevel: next, isStopActive: stop != nil,
                                fxRate: rate, valueCNY: valueCNY,
                                previousPnl: previous, previousPnlDate: previousDate)
        }
        let complete = views.allSatisfy { $0.value != nil }
        let totalValue = views.reduce(0.0) { $0 + ($1.valueCNY ?? 0) }
        let totalCost = views.reduce(0.0) { $0 + $1.position.costValue * $1.fxRate }
        let totalAssets = totalValue + safeCash
        for i in views.indices {
            guard totalAssets > 0, let value = views[i].valueCNY else { continue }
            views[i].weight = value / totalAssets
        }
        return Portfolio(views: views, totalValue: totalValue, totalCost: totalCost,
                         totalPnl: complete ? views.reduce(0.0) { $0 + ($1.totalPnl ?? 0) * $1.fxRate } : nil,
                         todayPnl: complete ? views.reduce(0.0) { $0 + ($1.todayPnl ?? 0) * $1.fxRate } : nil,
                         hasCompleteValuation: complete, cash: safeCash)
    }

    public static func nextLevel(plan: Plan?, price: Double, done: Set<String>,
                                 buyBlocked: Bool = false) -> PlanLevel? {
        guard let plan else { return nil }
        let pending = plan.levels.filter { $0.kind != .stop && !done.contains($0.id) }
        let buys = buyBlocked ? [] : pending.filter { $0.kind == .buy }
        let sells = pending.filter { $0.kind == .sell }
        let buy = buys.filter { $0.price <= price }.max { $0.price < $1.price }
            ?? buys.min { $0.price < $1.price }
        let sell = sells.filter { $0.price >= price }.min { $0.price < $1.price }
            ?? sells.max { $0.price < $1.price }
        switch (buy, sell) {
        case let (b?, s?): return abs(b.price - price) <= abs(s.price - price) ? b : s
        case let (b?, nil): return b
        case let (nil, s?): return s
        default: return nil
        }
    }
}
