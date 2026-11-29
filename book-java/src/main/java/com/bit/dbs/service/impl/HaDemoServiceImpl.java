package com.bit.dbs.service.impl;

import com.bit.dbs.exception.BasicException;
import com.bit.dbs.service.HaDemoService;
import com.bit.dbs.vo.HaLogData;
import com.bit.dbs.vo.HaStatusData;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.time.Instant;
import java.time.LocalDateTime;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * HA 演练后端实现。
 *
 * 安全边界：
 * - 只允许执行固定的三个脚本子命令；
 * - 脚本通过 sudoers 授权，参数不可由前端拼接；
 * - status/log 不查业务表，数据库切换期间仍可用；
 * - failover 异步启动，HTTP 请求不会被 gs_ctl 阻塞。
 */
@Slf4j
@Service
public class HaDemoServiceImpl implements HaDemoService {

    private static final DateTimeFormatter TIME_FORMAT = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ss");
    private static final int MAX_LOG_LINES = 300;

    @Value("${book.ha-demo.enabled:true}")
    private boolean enabled;

    @Value("${book.ha-demo.script:/opt/book-app/bin/ha-demo.sh}")
    private String script;

    @Value("${book.ha-demo.log-file:/opt/book-app/ha-demo/failover.log}")
    private String logFile;

    private final Object startLock = new Object();

    @Override
    public HaStatusData status() {
        ensureEnabled();
        CommandResult result = runStatus();
        HaStatusData data = parseStatus(result.output);
        if (data.getLocalRole() == null) {
            log.error("读取 HA 状态失败，exit={}, output={}", result.exitCode, result.trimmed());
            throw new BasicException(500, "无法读取 HA 状态，请检查 ha-demo.sh 与 sudo 权限");
        }
        if (result.exitCode != 0) {
            data.setMessage("ha-demo.sh status 返回 " + result.exitCode);
        }
        return data;
    }

    @Override
    public HaLogData log() {
        ensureEnabled();
        HaLogData data = new HaLogData();
        data.setLines(new ArrayList<>());
        data.setRunning(false);

        Path path = Paths.get(logFile);
        if (!Files.isRegularFile(path)) {
            return data;
        }
        try {
            List<String> all = Files.readAllLines(path, StandardCharsets.UTF_8);
            int from = Math.max(0, all.size() - MAX_LOG_LINES);
            List<String> lines = new ArrayList<>(all.subList(from, all.size()));
            data.setLines(lines);
            data.setResult(findResult(lines));
            data.setUpdatedAt(LocalDateTime.ofInstant(
                    Instant.ofEpochMilli(path.toFile().lastModified()), ZoneId.systemDefault())
                    .format(TIME_FORMAT));
            data.setRunning(Files.exists(path.resolveSibling("running")));
        } catch (IOException e) {
            log.error("读取 HA 日志失败: {}", path, e);
            throw new BasicException(500, "读取 HA 日志失败");
        }
        return data;
    }

    @Override
    public void startFailover() {
        ensureEnabled();
        HaStatusData current = status();
        if (current.isRunning()) {
            throw new BasicException(409, "切换正在进行，请等待当前演练结束");
        }
        if (!current.isCanFailover()) {
            throw new BasicException(400, "当前不满足切换条件：mode=" + current.getMode()
                    + "，复制进度=" + nullToDash(current.getSyncPercent())
                    + "，备库状态=" + nullToDash(current.getPeerState()));
        }

        synchronized (startLock) {
            ProcessBuilder builder = new ProcessBuilder("sudo", "-n", script, "failover");
            builder.redirectErrorStream(true);
            builder.redirectOutput(ProcessBuilder.Redirect.DISCARD);
            Process process;
            try {
                process = builder.start();
            } catch (IOException e) {
                log.error("启动 HA failover 脚本失败", e);
                throw new BasicException(500, "启动切换脚本失败，请检查 sudo 配置");
            }

            try {
                if (process.waitFor(1, TimeUnit.SECONDS) && process.exitValue() != 0) {
                    throw new BasicException(500, "切换脚本启动失败，请查看实时日志");
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                process.destroyForcibly();
                throw new BasicException(500, "启动切换脚本被中断");
            }

            Thread watcher = new Thread(() -> {
                try {
                    process.waitFor();
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                }
            }, "ha-demo-watcher");
            watcher.setDaemon(true);
            watcher.start();
            log.info("HA failover 已启动");
        }
    }

    private CommandResult runStatus() {
        ProcessBuilder builder = new ProcessBuilder("sudo", "-n", script, "status");
        builder.redirectErrorStream(true);
        Process process = null;
        try {
            process = builder.start();
            if (!process.waitFor(12, TimeUnit.SECONDS)) {
                process.destroyForcibly();
                throw new BasicException(500, "读取 HA 状态超时");
            }
            return new CommandResult(process.exitValue(), read(process.getInputStream()));
        } catch (IOException e) {
            log.error("执行 HA status 失败", e);
            throw new BasicException(500, "执行 HA 状态脚本失败，请检查服务器配置");
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            if (process != null) {
                process.destroyForcibly();
            }
            throw new BasicException(500, "读取 HA 状态被中断");
        }
    }

    private String read(InputStream input) throws IOException {
        StringBuilder output = new StringBuilder();
        try (BufferedReader reader = new BufferedReader(
                new InputStreamReader(input, StandardCharsets.UTF_8))) {
            String line;
            while ((line = reader.readLine()) != null) {
                if (output.length() < 20000) {
                    output.append(line).append('\n');
                }
            }
        }
        return output.toString();
    }

    private HaStatusData parseStatus(String output) {
        HaStatusData data = new HaStatusData();
        for (String raw : output.split("\\R")) {
            int index = raw.indexOf('=');
            if (index <= 0) {
                continue;
            }
            String key = raw.substring(0, index).trim();
            String value = raw.substring(index + 1).trim();
            switch (key) {
                case "LOCAL_HOST":
                    data.setLocalHost(value);
                    break;
                case "REMOTE_HOST":
                    data.setRemoteHost(value);
                    break;
                case "LOCAL_ROLE":
                    data.setLocalRole(value);
                    break;
                case "LOCAL_DB_STATE":
                    data.setLocalDbState(value);
                    break;
                case "REMOTE_ROLE":
                    data.setRemoteRole(value);
                    break;
                case "REMOTE_DB_STATE":
                    data.setRemoteDbState(value);
                    break;
                case "REMOTE_REACHABLE":
                    data.setRemoteReachable("1".equals(value));
                    break;
                case "SYNC_PERCENT":
                    data.setSyncPercent(value);
                    break;
                case "SYNC_STATE":
                    data.setSyncState(value);
                    break;
                case "PEER_STATE":
                    data.setPeerState(value);
                    break;
                case "INITIAL_PRIMARY":
                    data.setInitialPrimary(value);
                    break;
                case "INITIAL_STANDBY":
                    data.setInitialStandby(value);
                    break;
                case "MODE":
                    data.setMode(value);
                    break;
                case "CAN_FAILOVER":
                    data.setCanFailover("1".equals(value));
                    break;
                case "RUNNING":
                    data.setRunning("1".equals(value));
                    break;
                case "TIMESTAMP":
                    data.setTimestamp(value);
                    break;
                default:
                    break;
            }
        }
        return data;
    }

    private String findResult(List<String> lines) {
        for (int i = lines.size() - 1; i >= 0; i--) {
            String line = lines.get(i);
            int index = line.indexOf("RESULT=");
            if (index >= 0) {
                return line.substring(index + "RESULT=".length()).trim();
            }
        }
        return null;
    }

    private String nullToDash(String value) {
        return value == null || value.isEmpty() ? "-" : value;
    }

    private void ensureEnabled() {
        if (!enabled) {
            throw new BasicException(503, "HA 演练功能未启用");
        }
    }

    private static class CommandResult {
        private final int exitCode;
        private final String output;

        private CommandResult(int exitCode, String output) {
            this.exitCode = exitCode;
            this.output = output;
        }

        private String trimmed() {
            if (output == null || output.trim().isEmpty()) {
                return "无输出";
            }
            String value = output.trim().replaceAll("\\s+", " ");
            return value.length() > 500 ? value.substring(0, 500) : value;
        }
    }
}
