package com.bit.dbs.mapper;

import com.bit.dbs.vo.DashboardData;
import org.apache.ibatis.annotations.Mapper;
import org.apache.ibatis.annotations.Param;

import java.util.List;

/**
 * 数据大屏只读查询，不写任何表。
 */
@Mapper
public interface DashboardMapper {

    Long countBooks();

    Long sumStock();

    Long countBorrows();

    Long countUsers();

    Long countTodayActions();

    /**
     * 返回指定时间之后的所有借阅时间戳，按日期聚合在 Java 侧完成，
     * 避免依赖 MySQL 的 from_unixtime/date_format，兼容 Gauss/PostgreSQL。
     */
    List<Long> selectBorrowTimes(@Param("startMs") long startMs);

    List<DashboardData.NameValue> selectTopBooks();

    List<DashboardData.NameValue> selectStockTop();

    List<DashboardData.NameValue> selectRoleDistribution();

    List<DashboardData.NameValue> selectActionDistribution();

    List<DashboardData.RecentLog> selectRecentLogs();
}
