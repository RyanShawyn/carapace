import Foundation
import SQLite3
import CarapaceCore

var checks = 0
var failures: [String] = []
func check(_ condition: @autoclosure () throws -> Bool, _ name: String) {
    checks += 1
    do { if try !condition() { failures.append(name) } }
    catch { failures.append("\(name): \(error.localizedDescription)") }
}
func expectError(_ name: String, _ body: () throws -> Void) {
    checks += 1
    do { try body(); failures.append(name) } catch { }
}
func fixture() throws -> (Store, URL) {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    return (try Store(path: directory.appendingPathComponent("store.sqlite3").path), directory)
}

do {
    let (store, directory) = try fixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let p = try store.addPosition(code: "600000", name: "测试", quantity: 100, cost: 10)
    let buy = PlanLevel(id: "buy", price: 9, kind: .buy, quantity: 20, condition: "")
    let sell = PlanLevel(id: "sell", price: 15, kind: .sell, quantity: 30, condition: "")
    _ = try store.updatePlan(positionId: p.id, levels: [buy, sell], nextReview: "2026-12-01")
    expectError("反向关联必须拒绝") {
        _ = try store.recordTrade(positionId: p.id, side: .buy, quantity: 1, price: 15, levelId: "sell")
    }
    let trade = try store.recordTrade(positionId: p.id, side: .sell, quantity: 30, price: 16, levelId: "sell")
    check(trade.matchedLevel?.id == "sell", "使用稳定档位 ID")
    check(trade.change.planVersion == 1, "记录计划版本")
    check(try store.executedLevelPrices(positionId: p.id) == ["sell"], "执行状态按 ID")
    expectError("不能重复执行同一档") {
        _ = try store.recordTrade(positionId: p.id, side: .sell, quantity: 1, price: 16, levelId: "sell")
    }
    check(try store.changes(positionId: p.id, type: .open, limit: 1).count == 1, "历史过滤先于 limit")
    check(try store.changes(positionId: p.id, type: .plan, limit: 0).isEmpty, "非法 limit 不返回错误数据")
    expectError("复盘日期校验") {
        _ = try store.updatePlan(positionId: p.id, levels: [buy], nextReview: "bad")
    }
    expectError("计划版本冲突") {
        _ = try store.updatePlan(positionId: p.id, levels: [], ifVersion: 2)
    }
    let bought = try store.recordTrade(positionId: p.id, side: .buy, quantity: 100, price: 20, fee: 2)
    check(abs(bought.position.avgCost - ((70 * 10 + 100 * 20 + 2) / 170)) < 0.0001, "买入费用计入成本")
    check(try store.verifyAll() == 0, "投影与流水一致")

    let quoteless = PortfolioBuilder.build(positions: [bought.position], plans: [:], quotes: [:], executed: [:])
    check(quoteless.views[0].value == nil && quoteless.totalPnl == nil, "无报价不估值")
    check(quoteless.views[0].nextLevel == nil, "无报价不推荐下一档")

    let signal = AlertSignal(id: "review:1:2026-01-01", kind: .review, title: "到期",
                             detail: "测试", category: .review)
    try store.syncAlerts([signal])
    try store.acknowledgeAlert(id: signal.id)
    try store.syncAlerts([signal])
    check(try store.alerts().first?.isAcknowledged == true, "确认状态跨刷新保留")
    try store.syncAlerts([])
    check(try store.alerts().isEmpty, "恢复后移除活动提醒")
    check(try store.alerts(includeResolved: true).first?.resolvedAt != nil, "恢复状态归档")

    let changed = PlanLevel(id: "buy", price: 12, kind: .buy, quantity: 20, condition: "")
    let diff = Store.diff(old: [buy, sell], new: [changed])
    check(diff.added.isEmpty && diff.changed.count == 1 && diff.removed == [sell], "diff 使用稳定 ID")
} catch { failures.append("fixture: \(error)") }

let level = PlanLevel(id: "level", price: 10, kind: .buy, quantity: 10, condition: "")
let old = Quote(code: "A", name: "A", price: 11, prevClose: 10, time: "", source: .eastmoney)
let same = Quote(code: "A", name: "A", price: 10, prevClose: 10, time: "", source: .eastmoney)
check(AlertEngine.crossed(previous: old, current: same, level: level), "向下穿越触发")
check(!AlertEngine.crossed(previous: same, current: same, level: level), "持续触及不重复触发")


// MARK: - v5 import

do {
    let (store, directory) = try fixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let account = try store.defaultAccount()!
    let csv = """
    成交日期,证券代码,证券名称,买卖方向,成交数量,成交价格,成交金额,佣金,印花税,过户费,成交编号
    2026-01-02,600000,浦发银行,买入,100,10.00,1000.00,1.00,0,0,T001
    2026-01-03,600000,浦发银行,卖出,40,12.00,480.00,1.00,0.48,0,T002
    """
    let preview = try ImportService.preview(data: Data(csv.utf8), accountId: account.id, store: store)
    check(preview.summary.ready == 2, "交割单预览识别两行")
    check(preview.mapping["code"] == "证券代码", "自动映射证券代码")
    let result = try ImportService.commit(preview: preview, accountId: account.id,
                                          broker: "测试券商", fileName: "test.csv", store: store)
    check(result.imported == 2, "交割单导入两笔")
    let positions = try store.positions()
    check(positions.count == 1 && abs(positions[0].quantity - 60) < 0.0001,
          "导入后持仓为 60")
    check(try store.executions(batchId: result.batch.id).count == 2, "成交事实保留两行")
    let duplicate = try ImportService.preview(data: Data(csv.utf8), accountId: account.id, store: store)
    check(duplicate.summary.duplicate == 2, "重复导入识别为重复")
    _ = try ImportService.rollback(batchId: result.batch.id, store: store)
    let after = try store.positions(includeClosed: true).first
    check(after == nil || after?.quantity == 0, "回滚后持仓归零")
    check(try store.importBatches().first?.status == .voided, "回滚批次标记")
    let parsed = CSVParser.parse("a,b\n\"x,1\",2\n")
    check(parsed.headers == ["a", "b"] && parsed.rows.first?.first == "x,1", "CSV 引号解析")
} catch { failures.append("import: \(error)") }

// MARK: - watch

do {
    let (store, directory) = try fixture()
    defer { try? FileManager.default.removeItem(at: directory) }

    let watch = try store.addWatch(code: "601318", name: "中国平安", source: .eastmoney,
                                   unit: .share, watchPrice: 50, note: "等季报")
    check(watch.kind == .watch && watch.quantity == 0 && watch.avgCost == 0, "观察项数量/成本为 0")
    check(try store.watches().count == 1, "观察列表可查")
    check(try store.positions().isEmpty, "持仓查询不含观察")
    check(try store.trackedPositions().count == 1, "行情列表包含观察")
    expectError("观察不能重复") {
        _ = try store.addWatch(code: "601318", name: "中国平安")
    }

    let buy = PlanLevel(price: 48, kind: .buy, quantity: nil, condition: "跌破首档")
    _ = try store.updatePlan(positionId: watch.id, levels: [buy])
    check(try store.plan(positionId: watch.id)?.levels.count == 1, "观察计划允许数量为空")
    expectError("观察计划拒绝卖出档") {
        _ = try store.updatePlan(positionId: watch.id,
                                 levels: [PlanLevel(price: 55, kind: .sell, quantity: 100, condition: "")])
    }

    let holding = try store.convertWatchToHolding(id: watch.id, quantity: 1000, cost: 49)
    check(holding.kind == .holding && abs(holding.quantity - 1000) < 0.0001, "观察转持仓")
    check(try store.watches().isEmpty, "转换后观察行删除")
    check(try store.plan(positionId: holding.id)?.levels.first?.kind == .buy, "转换继承买入档")
    check(try store.changes(positionId: holding.id).contains { $0.type == .open }, "转换写入建仓流水")
    check(try store.verifyAll() == 0, "观察转持仓后投影一致")
    expectError("已有持仓不能再观察") {
        _ = try store.addWatch(code: "601318", name: "中国平安")
    }

    let tracked = try store.addWatch(code: "600000", name: "浦发银行", watchPrice: 9)
    let bought = try store.addPosition(code: "600000", name: "浦发银行", quantity: 100, cost: 10)
    check(try store.watches().allSatisfy { $0.id != tracked.id }, "买入时消化观察项")
    check(try store.positions().contains { $0.id == bought.id }, "买入生成持仓")
    check(try store.positions().count == 2, "持仓只含真实买入")

    let old = try store.addPosition(code: "000001", name: "平安银行", quantity: 100, cost: 10,
                                    plan: [PlanLevel(id: "b", price: 9, kind: .buy, quantity: 20, condition: ""),
                                           PlanLevel(id: "s", price: 15, kind: .sell, quantity: 30, condition: "")])
    _ = try store.clearPosition(positionId: old.id, price: 12)
    let carried = try store.carryClosedToWatch(positionId: old.id, watchPrice: 12, note: "清仓保留")
    let carriedPlan = try store.plan(positionId: carried.id)
    check(carried.kind == .watch && carried.watchPrice == 12, "清仓后保留观察")
    check(carriedPlan?.levels.count == 1 && carriedPlan?.levels.first?.kind == .buy
          && carriedPlan?.levels.first?.quantity == nil, "只带走未执行买入档")
    check(try store.position(id: old.id)?.status == .closed, "原清仓行保留")

    try store.syncAlerts([AlertSignal(id: "watch:test", kind: .watch,
                                      title: "观察提醒", detail: "测试", category: .watch)])
    check(try store.alerts().first?.kind == .watch, "观察提醒可落库")

    let hk = try store.addWatch(code: "00700", name: "腾讯控股",
                                market: .hk, quoteKey: "116.00700")
    check(hk.market == .hk && hk.quoteCode == "116.00700" && hk.currency == "HKD",
          "港股观察与行情键")
    let hkHolding = try store.convertWatchToHolding(id: hk.id, quantity: 100, cost: 400)
    check(hkHolding.market == .hk && hkHolding.quoteCode == "116.00700"
          && hkHolding.currency == "HKD", "港股观察转持仓")
    check(try store.verifyAll() == 0, "港股建仓后投影一致")

    let index = try store.addWatch(code: "000001", name: "上证指数",
                                   market: .index, quoteKey: "1.000001")
    check(index.market == .index && index.quoteCode == "1.000001", "指数观察")
    let us = try store.addWatch(code: "AAPL", name: "苹果",
                                market: .us, quoteKey: "105.AAPL")
    expectError("美股不能转持仓") {
        _ = try store.convertWatchToHolding(id: us.id, quantity: 10, cost: 300)
    }
    check(try store.watches().count == 3, "指数与美股在观察列表")
} catch { failures.append("watch: \(error)") }

// MARK: - symbol search

do {
    let sample = """
    var suggestvalue="中国平安,11,601318,sh601318,中国平安,,中国平安,99,1;\
    上证指数,11,000001,sh000001,上证指数,,上证指数,99,1;\
    平安银行,11,000001,sz000001,平安银行,,平安银行,99,1;\
    沪深300ETF华泰柏瑞,203,510300,sh510300,沪深300ETF华泰柏瑞,,沪深300ETF华泰柏瑞,99,1;\
    西部利得量化成长混合A,201,000006,of000006,西部利得量化成长混合A,,西部利得量化成长混合A,99,1;\
    腾讯控股,31,00700,00700,腾讯控股,,腾讯控股,99,1;\
    苹果,41,aapl,aapl,苹果,,苹果,99,1;";
    """
    let results = try QuoteService.parseSymbolSearch(Data(sample.utf8))
    check(results.contains { $0.code == "601318" && $0.name == "中国平安" }, "搜索到中国平安")
    check(results.contains {
        $0.name == "上证指数" && $0.instrumentMarket == .index && $0.quoteKey == "1.000001"
    }, "搜索识别上证指数")
    check(results.contains { $0.code == "000001" && $0.name == "平安银行" }, "区分沪指与深股")
    check(results.contains {
        $0.code == "510300" && $0.source == .eastmoney && $0.unit == .share
    }, "搜索识别场内 ETF")
    check(results.contains {
        $0.code == "000006" && $0.source == .fund && $0.unit == .fund
    }, "搜索识别场外基金")
    check(results.contains {
        $0.code == "00700" && $0.instrumentMarket == .hk && $0.quoteKey == "116.00700"
    }, "搜索识别港股")
    check(results.contains {
        $0.code.lowercased() == "aapl" && $0.instrumentMarket == .us && !$0.canHold
    }, "搜索识别美股且不可建仓")
} catch { failures.append("search: \(error)") }

// MARK: - 招行积存金涨跌口径

do {
    // 基准 772.60，昨收（00:00 卖出价）771.50，点差 5。
    let base = Quote(code: "AU9999", name: "沪金99", price: 772.60,
                     prevClose: 779.99, time: "2026-12-02 13:08:44", source: .sina)
    let q = QuoteService.cmbQuote(base: base, code: "AU9999", spread: 5, prevSell: 771.5)
    check(abs(q.price - 775.1) < 0.0001, "招行买入价 = 基准 + 点差/2")
    check(abs((q.sellPrice ?? 0) - 770.1) < 0.0001, "招行卖出价 = 基准 − 点差/2")
    check(abs(q.change - (q.valuationPrice - q.prevValuationPrice)) < 0.0001,
          "涨跌与今日盈亏同口径")
    check(q.changePct < 0, "基准低于昨收时涨跌为负，不再与负收益反向")
    let zero = QuoteService.cmbQuote(base: base, code: "AU9999", spread: 5, prevSell: 770.1)
    check(abs(zero.change) < 0.0001, "基准等于昨收时涨跌为 0")
}

// MARK: - 招行积存金零点基准

do {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = MarketHours.zone
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    func t(_ s: String) -> Date { f.date(from: s)! }
    let dayStart = t("2026-12-03 00:00:00")

    // 零点后行情仍停在零点前的最后一笔：先不锁定，返回当前价占位。
    let stale = QuoteService.chooseCMBDayBaseline(
        currentSell: 800.0, currentAt: t("2026-12-02 23:29:00"),
        dayStart: dayStart, lastSell: 800.0, lastAt: t("2026-12-02 23:29:00"))
    check(!stale.finalized && abs(stale.baseline - 800.0) < 0.0001,
          "零点后仍无新成交时不锁定基准")

    // 00:11 第一笔成交离零点比 23:29 更近：用它。
    let fresh = QuoteService.chooseCMBDayBaseline(
        currentSell: 790.0, currentAt: t("2026-12-03 00:11:00"),
        dayStart: dayStart, lastSell: 800.0, lastAt: t("2026-12-02 23:29:00"))
    check(fresh.finalized && abs(fresh.baseline - 790.0) < 0.0001,
          "零点后第一笔成交离零点更近时用它")

    // 23:59:50 比 00:00:30 更靠近零点：沿用零点前那笔。
    let near = QuoteService.chooseCMBDayBaseline(
        currentSell: 791.0, currentAt: t("2026-12-03 00:00:30"),
        dayStart: dayStart, lastSell: 792.0, lastAt: t("2026-12-02 23:59:50"))
    check(near.finalized && abs(near.baseline - 792.0) < 0.0001,
          "零点前最后一笔更近时用它")

    // 错过夜盘且零点前旧价离零点太远：用早盘第一笔。
    let missed = QuoteService.chooseCMBDayBaseline(
        currentSell: 800.0, currentAt: t("2026-12-03 09:05:00"),
        dayStart: dayStart, lastSell: 780.0, lastAt: t("2026-12-02 18:00:00"))
    check(missed.finalized && abs(missed.baseline - 800.0) < 0.0001,
          "错过夜盘且旧价离零点太远时用早盘第一笔")

    // 周末/长假期间没有新行情：沿用节前最后一笔。
    let weekend = QuoteService.chooseCMBDayBaseline(
        currentSell: 800.0, currentAt: t("2026-12-07 09:01:00"),
        dayStart: t("2026-12-07 00:00:00"),
        lastSell: 790.0, lastAt: t("2026-12-05 02:30:00"))
    check(weekend.finalized && abs(weekend.baseline - 790.0) < 0.0001,
          "周末/长假沿用节前最后一笔")

    // 行情时间不可用：沿用上次价格。
    let unknown = QuoteService.chooseCMBDayBaseline(
        currentSell: 800.0, currentAt: nil,
        dayStart: dayStart, lastSell: 790.0, lastAt: t("2026-12-02 23:29:00"))
    check(unknown.finalized && abs(unknown.baseline - 790.0) < 0.0001,
          "行情时间不可用时沿用上次价格")
}

// MARK: - 招行市场中心行情

do {
    let sample = #"""
    {"success":true,"code":"SUC0000","data":{"NowTime":"2026/12/03 10:30:00",
     "MarketDay":true,"QuotedPrice":true,
     "FQAMBPRCZ1":{"zPrcDpt":"1.20","zDvlCur":"1.00","zBuyPrc":"800.20","zSelPrc":"795.20"}}}
    """#
    let market = QuoteService.parseCMBMarketCenter(Data(sample.utf8))
    check(market != nil, "解析招行市场中心报价")
    if let market {
        check(abs(market.buy - 800.2) < 0.0001, "招行买入价")
        check(abs(market.sell - 795.2) < 0.0001, "招行卖出价")
        let q = QuoteService.cmbQuote(market: market, code: "AU9999")
        check(q.source == .cmb && !q.isEstimated, "主行情不标估算")
        check(abs(q.price - 800.2) < 0.0001 && abs(q.prevClose - 799.0) < 0.0001,
              "现价与昨收都按买入价")
        check(abs((q.sellPrice ?? 0) - 795.2) < 0.0001
              && abs((q.prevSellPrice ?? 0) - 794.2) < 0.0001,
              "卖出价与昨卖都按卖出价")
        check(abs(q.change - 1.2) < 0.0001, "涨跌用买入价日涨跌")
        check(q.time == "2026-12-03 10:30:00", "招行时间格式")

        let position = Position(id: 101, code: "AU9999", name: "示例黄金", source: .cmb,
                                unit: .gram, quantity: 10, avgCost: 780, status: .open,
                                openedAt: "2026-01-01")
        let portfolio = PortfolioBuilder.build(positions: [position], plans: [:],
                                               quotes: ["AU9999": q], executed: [:])
        check(abs((portfolio.views[0].todayPnl ?? 0) - 10.0) < 0.01,
              "招行今日盈亏按卖出价日涨跌（zDvlCur）")
        check(abs((portfolio.views[0].totalPnl ?? 0) - 152.0) < 0.01,
              "招行持仓盈亏按卖出价估值")
    }

    let closed = #"""
    {"success":true,"code":"SUC0000","data":{"NowTime":"2026/12/03 10:30:00",
     "MarketDay":false,"QuotedPrice":true,
     "FQAMBPRCZ1":{"zPrcDpt":"1.20","zDvlCur":"1.00","zBuyPrc":"800.20","zSelPrc":"795.20"}}}
    """#
    check(QuoteService.parseCMBMarketCenter(Data(closed.utf8)) == nil, "非交易日不采用招行报价")

    let broken = #"{"success":false,"code":"MDU0902","msg":"系统处理异常","data":null}"#
    check(QuoteService.parseCMBMarketCenter(Data(broken.utf8)) == nil, "招行接口异常返回 nil")

    let inverted = #"""
    {"success":true,"code":"SUC0000","data":{"NowTime":"2026/12/03 10:30:00",
     "MarketDay":true,"QuotedPrice":true,
     "FQAMBPRCZ1":{"zPrcDpt":"1.20","zDvlCur":"1.00","zBuyPrc":"795.20","zSelPrc":"800.20"}}}
    """#
    check(QuoteService.parseCMBMarketCenter(Data(inverted.utf8)) == nil, "买入价低于卖出价视为异常")
}

// MARK: - HK valuation

    let hk = Position(id: 99, code: "00700", name: "腾讯控股", source: .eastmoney,
                      unit: .share, quantity: 100, avgCost: 400, status: .open,
                      openedAt: "2026-11-01", kind: .holding, market: .hk,
                      quoteKey: "116.00700")
    let quote = Quote(code: "00700", name: "腾讯控股", price: 420, prevClose: 410,
                      time: "2026-11-06 14:00:00", source: .eastmoney)
    let portfolio = PortfolioBuilder.build(positions: [hk], plans: [:],
                                           quotes: ["116.00700": quote], executed: [:],
                                           hkdRate: 0.85)
    check(abs((portfolio.views[0].value ?? 0) - 42_000) < 0.01, "港股原币市值")
    check(abs(portfolio.totalValue - 35_700) < 0.01, "港股按汇率折算市值")
    check(abs((portfolio.todayPnl ?? 0) - 850) < 0.01, "港股今日盈亏折算")
    check(abs((portfolio.totalPnl ?? 0) - 1_700) < 0.01, "港股未实现盈亏折算")
    check(abs((portfolio.views[0].weight ?? 0) - 1) < 0.0001, "港股仓位按折算市值")
    check(abs((portfolio.views[0].returnPct ?? 0) - 5) < 0.0001, "港股收益率不受汇率影响")

// MARK: - 基金今日盈亏口径

do {
    let fund = Position(id: 100, code: "000001", name: "示例债券", source: .fund,
                        unit: .fund, quantity: 1000, avgCost: 1.0, status: .open,
                        openedAt: "2026-01-01", market: .cn)
    let yesterday = MarketHours.dateString(Date().addingTimeInterval(-86_400))
    let previous = Quote(code: "000001", name: "示例债券", price: 1.05, prevClose: 1.0,
                         time: "\(yesterday) 20:00:00", source: .fund)
    let prevPortfolio = PortfolioBuilder.build(positions: [fund], plans: [:],
                                               quotes: ["000001": previous], executed: [:])
    check(abs((prevPortfolio.views[0].value ?? 0) - 1050) < 0.01, "基金按前一日净值估值")
    check(abs((prevPortfolio.views[0].todayPnl ?? -1)) < 0.01, "前一日净值不计入今日盈亏")
    check(abs((prevPortfolio.views[0].previousPnl ?? 0) - 50) < 0.01, "前一日净值收益单独展示")
    check(prevPortfolio.views[0].previousPnlDate == yesterday, "前一日净值收益带净值日期")
    check(abs((prevPortfolio.views[0].totalPnl ?? 0) - 50) < 0.01, "基金总盈亏照常计算")

    let today = MarketHours.dateString()
    let current = Quote(code: "000001", name: "示例债券", price: 1.05, prevClose: 1.0,
                        time: "\(today) 20:00:00", source: .fund)
    let todayPortfolio = PortfolioBuilder.build(positions: [fund], plans: [:],
                                                quotes: ["000001": current], executed: [:])
    check(abs((todayPortfolio.views[0].todayPnl ?? 0) - 50) < 0.01, "当日净值计入今日盈亏")
    check(todayPortfolio.views[0].previousPnl == nil, "当日净值不再重复展示上一净值日收益")
}

// MARK: - v8 migration and agent writes

do {
    let (store, directory) = try fixture()
    defer { try? FileManager.default.removeItem(at: directory) }

    check(try store.schemaVersion() == 8, "schema v8")
    for table in ["ai_providers", "ai_models", "task_routes", "threads", "messages"] {
        check(try !store.tableExists(table), "v8 不创建 AI 表：\(table)")
    }
    check(try store.tableExists("cli_requests"), "v8 创建幂等表")

    let first = try store.writeIdempotentJSON(requestId: "r1", command: "test") { "{\"n\":1}" }
    let second = try store.writeIdempotentJSON(requestId: "r1", command: "test") { "{\"n\":2}" }
    check(first == second && first == "{\"n\":1}", "request_id 返回首次结果")

    let p = try store.addPosition(code: "600000", name: "测试", quantity: 100, cost: 10)
    let payload = """
    {"levels":[{"kind":"buy","price":9,"quantity":100,"condition":"回落"}],"description":"草稿","nextReview":"2026-12-01"}
    """
    let draft = try store.addDraft(kind: "plan", positionId: p.id, skill: "test",
                                   payload: payload, baseVersion: nil,
                                   baseQuantity: nil, profileId: nil, note: nil)
    let result = try DraftService.applyPlanDraft(draft, store: store)
    check(result.plan.levels.count == 1 && result.plan.levels[0].price == 9, "草稿应用为计划")
    check(try store.drafts(status: nil, limit: 10).first?.status == "applied", "草稿标记已应用")
} catch { failures.append("v8: \(error)") }

// MARK: - update version

do {
    check(UpdateVersion.compare("0.8.0", "0.7.1") > 0, "版本比较：主版本升级")
    check(UpdateVersion.compare("v0.8.0", "0.8") == 0, "版本比较：忽略 v 前缀和缺省段")
    check(UpdateVersion.compare("0.8.0-beta.1", "0.8.0") == 0, "版本比较：忽略预发布后缀")
    check(UpdateVersion.compare("0.7.10", "0.7.9") > 0, "版本比较：数字而非字典序")
    check(!UpdateVersion.isNewer("0.7.1", than: "0.7.1"), "同版本不算更新")
}

// MARK: - 0.8.3 fixes

do {
    let (store, directory) = try fixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let account = try store.defaultAccount()!

    // 手工建仓 + 导入同代码：合并到同一持仓周期
    _ = try store.addPosition(code: "600001", name: "测试一", quantity: 100, cost: 10)
    let csv = """
    成交日期,证券代码,证券名称,买卖方向,成交数量,成交价格,成交金额,佣金,印花税,过户费,成交编号
    2026-11-06,600001,测试一,买入,100,11.00,1100.00,0,0,0,I001
    """
    let preview = try ImportService.preview(data: Data(csv.utf8), accountId: account.id, store: store)
    let result = try ImportService.commit(preview: preview, accountId: account.id,
                                          broker: "测试", fileName: "merge.csv", store: store)
    check(result.imported == 1, "导入手工持仓成功")
    let merged = try store.positions()
    check(merged.count == 1 && abs(merged[0].quantity - 200) < 0.0001,
          "手工持仓与导入合并且只剩一条开放持仓")

    // 回滚后可以重新导入
    _ = try ImportService.rollback(batchId: result.batch.id, store: store)
    let again = try ImportService.preview(data: Data(csv.utf8), accountId: account.id, store: store)
    check(again.summary.ready == 1 && again.summary.duplicate == 0,
          "回滚后同一文件可重新预览")
    let recommit = try ImportService.commit(preview: again, accountId: account.id,
                                            broker: "测试", fileName: "merge.csv", store: store)
    check(recommit.imported == 1, "回滚后可重新导入")

    // 非 CNY 行直接标错误
    let usd = """
    成交日期,证券代码,证券名称,买卖方向,成交数量,成交价格,成交金额,币种
    2026-11-06,600002,测试二,买入,100,10.00,1000.00,USD
    """
    let usdPreview = try ImportService.preview(data: Data(usd.utf8), accountId: account.id, store: store)
    check(usdPreview.summary.errors == 1 && usdPreview.summary.needsReview == 0,
          "非 CNY 行标记为错误而不是待确认")

    // 金额不一致行：确认后按数量×价格导入
    let mismatch = """
    成交日期,证券代码,证券名称,买卖方向,成交数量,成交价格,成交金额
    2026-11-06,600003,测试三,买入,100,10.00,900.00
    """
    let mismatchPreview = try ImportService.preview(data: Data(mismatch.utf8), accountId: account.id, store: store)
    check(mismatchPreview.summary.needsReview == 1, "金额不一致标记待确认")
    let fixed = try ImportService.commit(preview: mismatchPreview, accountId: account.id,
                                         broker: "测试", fileName: "mismatch.csv",
                                         store: store, includeNeedsReview: true)
    check(fixed.imported == 1, "待确认行可按数量×价格修正导入")

    // 只有说明、没有档位也保留计划
    let metaOnly = try store.addPosition(code: "600004", name: "测试四",
                                         quantity: 100, cost: 10,
                                         description: "逻辑说明")
    let metaPlan = try store.plan(positionId: metaOnly.id)
    check(metaPlan?.description == "逻辑说明" && metaPlan?.levels.isEmpty == true,
          "无档位时也保留计划说明")

    // 通知去重与已读后重建
    try store.addNotificationIfNeeded(alertId: "n1", kind: "hit", title: "提醒")
    try store.addNotificationIfNeeded(alertId: "n1", kind: "hit", title: "提醒")
    check(try store.notifications().count == 1, "同一未读通知不重复写入")
    let notification = try store.notifications().first!
    try store.markNotificationRead(id: notification.id)
    check(try store.hasNotification(alertId: "n1"), "已读通知仍可查询")
    check(!(try store.hasNotification(alertId: "n-missing")), "未产生的提醒查不到通知")
    try store.addNotificationIfNeeded(alertId: "n1", kind: "hit", title: "提醒")
    check(try store.notifications().count == 2, "已读后可以再生成提醒")
} catch { failures.append("0.8.3 fixes: \(error)") }

do {
    let stop = PlanLevel(id: "stop", price: 20, kind: .stop, quantity: nil, condition: "暂停")
    let below = Quote(code: "A", name: "A", price: 19, prevClose: 19, time: "", source: .eastmoney)
    let above = Quote(code: "A", name: "A", price: 21, prevClose: 20, time: "", source: .eastmoney)
    check(AlertEngine.crossed(previous: below, current: above, level: stop),
          "停止买入档向上穿越触发")
    check(!AlertEngine.crossed(previous: above, current: above, level: stop),
          "持续高于停止档不重复触发")
}

// MARK: - P2 coverage

func shanghai(_ text: String) -> Date {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = MarketHours.zone
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.date(from: text)!
}

// 交易时段
check(MarketHours.isTrading(.share, at: shanghai("2026-11-09 10:00")), "A股上午交易")
check(!MarketHours.isTrading(.share, at: shanghai("2026-11-09 12:00")), "A股午休")
check(MarketHours.isTrading(.share, at: shanghai("2026-11-09 14:00")), "A股下午交易")
check(!MarketHours.isTrading(.share, at: shanghai("2026-11-07 10:00")), "周末不交易")
check(MarketHours.isTrading(.fund, at: shanghai("2026-11-09 21:00")), "基金工作日可查询")
check(!MarketHours.isTrading(.fund, at: shanghai("2026-11-07 12:00")), "基金周末不查询")
check(MarketHours.isTrading(.gram, at: shanghai("2026-11-09 21:00")), "黄金夜盘")
check(MarketHours.isTrading(.gram, at: shanghai("2026-11-10 02:00")), "黄金夜盘跨日")
check(!MarketHours.isTrading(.gram, at: shanghai("2026-11-10 04:00")), "黄金夜盘结束")
check(MarketHours.isTrading(.hk, at: shanghai("2026-11-09 10:00")), "港股上午")
check(!MarketHours.isTrading(.hk, at: shanghai("2026-11-09 12:30")), "港股午休")
check(MarketHours.isTrading(.hk, at: shanghai("2026-11-09 14:00")), "港股下午")

// 招行积存金 09:10–次日 02:00
check(!MarketHours.isTradingCMB(at: shanghai("2026-11-09 09:09")), "招行 09:10 前未开市")
check(MarketHours.isTradingCMB(at: shanghai("2026-11-09 09:10")), "招行 09:10 开市")
check(MarketHours.isTradingCMB(at: shanghai("2026-11-10 02:00")), "招行夜盘到 02:00")
check(!MarketHours.isTradingCMB(at: shanghai("2026-11-10 02:01")), "招行 02:00 后休市")
check(MarketHours.isTradingCMB(at: shanghai("2026-11-13 23:59")), "招行周五夜盘")
check(MarketHours.isTradingCMB(at: shanghai("2026-11-14 01:00")), "招行周六凌晨延续周五夜盘")
check(!MarketHours.isTradingCMB(at: shanghai("2026-11-14 09:10")), "招行周六白天休市")
check(!MarketHours.isTradingCMB(at: shanghai("2026-11-16 01:00")), "招行周一凌晨休市")
let cmbPosition = Position(id: 102, code: "AU9999", name: "示例黄金", source: .cmb,
                           unit: .gram, quantity: 1, avgCost: 1, status: .open,
                           openedAt: "2026-01-01")
check(MarketHours.isTrading(cmbPosition, at: shanghai("2026-11-09 22:00")), "持仓按招行时段判断")
check(!MarketHours.isTrading(cmbPosition, at: shanghai("2026-11-10 03:00")), "招行持仓夜间休市")

// 停止档生效后不再推荐买入档
let plan = Plan(id: 1, positionId: 1, version: 1, author: "user",
                description: nil, nextReview: nil, levels: [
                    PlanLevel(id: "b", price: 9, kind: .buy, quantity: 10, condition: ""),
                    PlanLevel(id: "s", price: 15, kind: .sell, quantity: 10, condition: "")
                ], updatedAt: "")
check(PortfolioBuilder.nextLevel(plan: plan, price: 10, done: [])?.kind == .buy,
      "无停止档时推荐买入档")
check(PortfolioBuilder.nextLevel(plan: plan, price: 10, done: [], buyBlocked: true)?.kind == .sell,
      "停止档生效后推荐卖出档")

// 记忆范围过滤与最近使用
do {
    let (store, directory) = try fixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try store.addMemory(scope: .global, scopeId: nil, kind: .principle,
                            title: "全局", content: "g", evidence: "", confidence: 0.8)
    let scoped = try store.addMemory(scope: .instrument, scopeId: "600000", kind: .fact,
                                     title: "标的", content: "i", evidence: "", confidence: 0.8)
    check(try store.memories(scope: .instrument).count == 1, "记忆按范围过滤")
    try store.touchMemories(ids: [scoped.id])
    check(try store.memories(scope: .instrument).first?.lastUsedAt != nil, "记忆记录最近使用")
} catch { failures.append("memory scope: \(error)") }

// v7 -> v8 迁移生成备份并删除旧 AI 表
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("store.sqlite3").path
    var db: OpaquePointer?
    check(sqlite3_open(path, &db) == SQLITE_OK, "创建 v7 测试库")
    let sql = """
    PRAGMA user_version = 7;
    CREATE TABLE ai_providers (id INTEGER PRIMARY KEY);
    CREATE TABLE ai_models (id INTEGER PRIMARY KEY);
    CREATE TABLE task_routes (id INTEGER PRIMARY KEY);
    CREATE TABLE threads (id INTEGER PRIMARY KEY);
    CREATE TABLE messages (id INTEGER PRIMARY KEY);
    """
    check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "写入 v7 结构")
    sqlite3_close(db)
    let store = try Store(path: path)
    check(try store.schemaVersion() == 8, "v7 迁移到 v8")
    check(try !store.tableExists("ai_providers"), "迁移删除旧 AI 表")
    check(FileManager.default.fileExists(atPath: path + ".7-backup"), "迁移前生成备份")
} catch { failures.append("migration: \(error)") }

// MARK: - 收益率与现金

do {
    let p = Position(id: 200, code: "000001", name: "示例股份", source: .eastmoney,
                     unit: .share, quantity: 100, avgCost: 10, status: .open,
                     openedAt: "2026-01-01")
    let up = Quote(code: "000001", name: "示例股份", price: 12, prevClose: 11,
                   time: "2026-12-03 10:00:00", source: .eastmoney)
    let upPort = PortfolioBuilder.build(positions: [p], plans: [:],
                                        quotes: ["000001": up], executed: [:],
                                        cash: 10_000)
    check(abs((upPort.views[0].returnPct ?? 0) - 20) < 0.0001, "收益率正收益")
    check(abs(upPort.totalValue - 1200) < 0.01, "现金不改变持仓市值")
    check(abs(upPort.totalAssets - 11_200) < 0.01, "总资产 = 持仓 + 现金")
    check(abs((upPort.views[0].weight ?? 0) - 1200.0 / 11_200) < 0.0001, "仓位按总资产为分母")
    check(abs((upPort.cashWeight ?? 0) - 10_000.0 / 11_200) < 0.0001, "现金占总资产比例")
    check(abs((upPort.todayPnl ?? 0) - 100) < 0.01, "现金不改变今日盈亏")

    let down = Quote(code: "000001", name: "示例股份", price: 8, prevClose: 9,
                     time: "2026-12-03 10:00:00", source: .eastmoney)
    let downPort = PortfolioBuilder.build(positions: [p], plans: [:],
                                          quotes: ["000001": down], executed: [:])
    check(abs((downPort.views[0].returnPct ?? 0) + 20) < 0.0001, "收益率负收益")
    check(downPort.cashWeight == 0, "无现金时现金仓位为 0")

    let cashOnly = PortfolioBuilder.build(positions: [], plans: [:], quotes: [:], executed: [:],
                                          cash: 10_000)
    check(abs(cashOnly.totalAssets - 10_000) < 0.01, "纯现金总资产")
    check(abs((cashOnly.cashWeight ?? 0) - 1) < 0.0001, "纯现金仓位为 100%")

    let noQuote = PortfolioBuilder.build(positions: [p], plans: [:], quotes: [:], executed: [:])
    check(noQuote.views[0].returnPct == nil, "无行情收益率为 nil")
    check(noQuote.totalAssets == 0, "无行情时总资产为现金")

    var zeroCost = p
    zeroCost.avgCost = 0
    let zeroPort = PortfolioBuilder.build(positions: [zeroCost], plans: [:],
                                          quotes: ["000001": up], executed: [:])
    check(zeroPort.views[0].returnPct == nil, "成本为 0 收益率为 nil")
}

do {
    let (store, directory) = try fixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    check(try store.cashBalance() == 0, "现金默认 0")
    try store.setCashBalance(10_000)
    check(abs(try store.cashBalance() - 10_000) < 0.001, "现金写入读回")
    try store.setCashBalance(10_000.55)
    check(abs(try store.cashBalance() - 10_000.55) < 0.001, "现金保留分")
    expectError("负现金被拒绝") { try store.setCashBalance(-1) }
    expectError("NaN 现金被拒绝") { try store.setCashBalance(.nan) }
    let reopened = try Store(path: directory.appendingPathComponent("store.sqlite3").path)
    check(abs(try reopened.cashBalance() - 10_000.55) < 0.001, "现金随数据库持久化")
} catch { failures.append("cash: \(error)") }

// MARK: - 涨跌显示两位小数

do {
    check(Fmt.signedPct(1.2345) == "+1.23%", "涨跌正数保留两位小数")
    check(Fmt.signedPct(-0.876) == "−0.88%", "涨跌负数保留两位小数")
    check(Fmt.signedPct(0) == "+0.00%", "涨跌为零显示 +0.00%")
}

if failures.isEmpty { print("CORE TESTS PASS \(checks) checks") }
else {
    print("CORE TESTS FAIL \(failures.count)/\(checks)")
    failures.forEach { print(" - \($0)") }
}
exit(failures.isEmpty ? 0 : 1)
