package com.bit.dbs.vo;

import lombok.Data;

/**
 * 网站内 HA 演练状态。字段来自服务器侧 ha-demo.sh 的 KEY=VALUE 输出。
 */
@Data
public class HaStatusData {

    private String localHost;
    private String remoteHost;

    private String localRole;
    private String localDbState;
    private String remoteRole;
    private String remoteDbState;

    private boolean remoteReachable;

    private String syncPercent;
    private String syncState;
    private String peerState;

    private String initialPrimary;
    private String initialStandby;

    /** normal / post-failover / unknown */
    private String mode;

    private boolean canFailover;
    private boolean running;

    private String timestamp;
    private String message;
}
