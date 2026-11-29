package com.bit.dbs.service.impl;

import com.bit.dbs.mapper.DashboardMapper;
import com.bit.dbs.service.DashboardService;
import com.bit.dbs.vo.DashboardData;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Service;

import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

@Service
public class DashboardServiceImpl implements DashboardService {

    private static final int TREND_DAYS = 14;

    @Autowired
    private DashboardMapper dashboardMapper;

    @Override
    public DashboardData getOverview() {
        DashboardData data = new DashboardData();

        DashboardData.Kpi kpi = new DashboardData.Kpi();
        kpi.setBookTotal(nvl(dashboardMapper.countBooks()));
        kpi.setStockTotal(nvl(dashboardMapper.sumStock()));
        kpi.setBorrowTotal(nvl(dashboardMapper.countBorrows()));
        kpi.setUserTotal(nvl(dashboardMapper.countUsers()));
        kpi.setTodayActions(nvl(dashboardMapper.countTodayActions()));
        data.setKpi(kpi);

        long startMs = LocalDate.now()
                .minusDays(TREND_DAYS - 1)
                .atStartOfDay(ZoneId.systemDefault())
                .toInstant()
                .toEpochMilli();
        data.setBorrowTrend(buildTrend(dashboardMapper.selectBorrowTimes(startMs)));
        data.setTopBooks(safeList(dashboardMapper.selectTopBooks()));
        data.setStockTop(safeList(dashboardMapper.selectStockTop()));
        data.setRoleDistribution(safeList(dashboardMapper.selectRoleDistribution()));
        data.setActionDistribution(safeList(dashboardMapper.selectActionDistribution()));

        List<DashboardData.RecentLog> logs = safeLogs(dashboardMapper.selectRecentLogs());
        formatLogTimes(logs);
        data.setRecentLogs(logs);
        return data;
    }

    /**
     * 数据库只返回借阅时间戳，这里按本地日期聚合并补齐最近 14 天，
     * 避免在 SQL 里使用 MySQL 专用的 from_unixtime/date_format。
     */
    private List<DashboardData.TrendPoint> buildTrend(List<Long> rows) {
        Map<LocalDate, Long> counts = new HashMap<>();
        if (rows != null) {
            for (Long timestamp : rows) {
                if (timestamp == null) {
                    continue;
                }
                LocalDate day = Instant.ofEpochMilli(timestamp)
                        .atZone(ZoneId.systemDefault())
                        .toLocalDate();
                counts.merge(day, 1L, Long::sum);
            }
        }

        DateTimeFormatter labelFormatter = DateTimeFormatter.ofPattern("MM-dd");
        LocalDate today = LocalDate.now();

        List<DashboardData.TrendPoint> result = new ArrayList<>(TREND_DAYS);
        for (int i = TREND_DAYS - 1; i >= 0; i--) {
            LocalDate day = today.minusDays(i);
            DashboardData.TrendPoint point = new DashboardData.TrendPoint();
            point.setDate(day.format(labelFormatter));
            point.setCount(counts.getOrDefault(day, 0L));
            result.add(point);
        }
        return result;
    }

    private void formatLogTimes(List<DashboardData.RecentLog> logs) {
        DateTimeFormatter timeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ss");
        for (DashboardData.RecentLog log : logs) {
            if (log.getActionTime() != null) {
                log.setTime(log.getActionTime().toInstant()
                        .atZone(ZoneId.systemDefault())
                        .toLocalDateTime()
                        .format(timeFormatter));
            }
        }
    }

    private List<DashboardData.NameValue> safeList(List<DashboardData.NameValue> list) {
        return list == null ? new ArrayList<>() : list;
    }

    private List<DashboardData.RecentLog> safeLogs(List<DashboardData.RecentLog> list) {
        return list == null ? new ArrayList<>() : list;
    }

    private long nvl(Long value) {
        return value == null ? 0L : value;
    }
}
