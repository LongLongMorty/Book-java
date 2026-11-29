package com.bit.dbs.controller;

import com.bit.dbs.entity.Privilege;
import com.bit.dbs.exception.BasicException;
import com.bit.dbs.service.HaDemoService;
import com.bit.dbs.utils.ResultBody;
import com.bit.dbs.utils.UserUtils;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import java.util.Collections;
import java.util.Map;

/**
 * 系统管理 - 高可用演练。
 *
 * 仅管理员可访问；真实操作交给服务器侧固定脚本，前端传入的参数只有确认字。
 */
@RestController
@RequestMapping("/system/ha")
public class HaDemoController {

    private static final String CONFIRM_WORD = "FAILOVER";

    @Autowired
    private HaDemoService haDemoService;

    @GetMapping("/status")
    public ResultBody status() {
        checkPrivilege();
        return ResultBody.success("查询成功", haDemoService.status());
    }

    @GetMapping("/log")
    public ResultBody log() {
        checkPrivilege();
        return ResultBody.success("查询成功", haDemoService.log());
    }

    @PostMapping("/failover")
    public ResultBody failover(@RequestBody(required = false) Map<String, String> body) {
        checkPrivilege();
        String confirm = body == null ? null : body.get("confirm");
        if (!CONFIRM_WORD.equals(confirm)) {
            throw new BasicException(400, "危险操作：请输入 " + CONFIRM_WORD + " 确认");
        }
        haDemoService.startFailover();
        return ResultBody.success("切换已启动，请查看实时日志",
                Collections.singletonMap("started", true));
    }

    private void checkPrivilege() {
        UserUtils.checkPrivilege(Privilege.PRI_EDIT, "用户无权限进行高可用演练");
    }
}
