package com.bit.dbs.vo;

import lombok.Data;

import java.util.List;

/**
 * HA 演练日志。只读取服务器侧脚本写出的日志文件，不查业务表。
 */
@Data
public class HaLogData {

    private List<String> lines;

    /** SUCCESS / FAILED... / null（尚未结束） */
    private String result;

    private String updatedAt;

    private boolean running;
}
