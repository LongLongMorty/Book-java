package com.bit.dbs.config;

import com.baomidou.mybatisplus.annotation.DbType;
import com.baomidou.mybatisplus.extension.plugins.MybatisPlusInterceptor;
import com.baomidou.mybatisplus.extension.plugins.inner.PaginationInnerInterceptor;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

/**
 * @author fanhongtao
 * 2022/10/13 15:30
 */
@Configuration
public class MybatisPlusConfig {

    /**
     * MYSQL / POSTGRE_SQL（Gauss/openGauss 使用 PostgreSQL 方言）
     */
    @Value("${mybatis-plus.db-type:MYSQL}")
    private String dbType;

    @Bean
    public MybatisPlusInterceptor mybatisPlusInterceptor() {
        MybatisPlusInterceptor interceptor = new MybatisPlusInterceptor();
        interceptor.addInnerInterceptor(new PaginationInnerInterceptor(
                DbType.valueOf(dbType.trim().toUpperCase())));
        return interceptor;
    }
}
