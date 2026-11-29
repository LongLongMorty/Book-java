package com.bit.dbs.service;

import com.bit.dbs.vo.HaLogData;
import com.bit.dbs.vo.HaStatusData;

/**
 * 网站内 openGauss 主备切换演练。
 *
 * 所有真实操作交给服务器侧固定脚本 /opt/book-app/bin/ha-demo.sh，
 * Java 进程不直接持有 gs_ctl/SSH 逻辑，也不拼接用户输入。
 */
public interface HaDemoService {

    HaStatusData status();

    HaLogData log();

    void startFailover();
}
