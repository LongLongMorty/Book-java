import Vue from 'vue'
import VueRouter from 'vue-router'
import Login from '../components/Login.vue'
import Home from '../components/Home.vue'
import Welcome from '../components/Welcome.vue'

Vue.use(VueRouter)

const routes = [
  {path: "/", redirect: "/login"},
  {path: "/login", component: Login},
  {
    path: "/dashboard",
    component: (resolve) => require(['@/views/Dashboard'], resolve)
  },
  // 兼容旧演示地址：#/ha → #/sys/ha
  {path: "/ha", redirect: "/sys/ha"},
  {
    path: "/home", component: Home,
    redirect: '/welcome',
    children: [
      {path: '/welcome', component: Welcome},
    ]
  },
  {
    path: "/books",
    hidden: true,
    component: Home,
    name: '书籍数据中心',
    meta: {icon: 'el-icon-reading'},
    children: [
      {
        path: '/list',
        hidden: true,
        component: (resolve) => require(['@/views/BookList'], resolve),
        name: '书籍列表'
      },
      {
        path: '/books/detail/:bookId',
        component: (resolve) => require(['@/views/BookDetail'], resolve)
      },
    ]
  },
  {
    path: "/borrow",
    hidden: true,
    component: Home,
    name: '书籍借阅服务',
    meta: {icon: 'el-icon-s-order'},
    children: [
      {
        path: '/borrow',
        hidden: true,
        component: (resolve) => require(['@/views/Borrow'], resolve),
        name: '借阅记录'
      }
    ]
  },
  {
    path: "/user",
    component: Home,
    children: [
      {
        path: "pwd",
        component: (resolve) => require(['@/views/PassWord'], resolve)
      },
      {
        path: "list",
        component: (resolve) => require(['@/views/UserList'], resolve)
      },
    ]
  },
  {
    path: "/sys",
    hidden: true,
    component: Home,
    name: '系统管理',
    meta: {icon: 'el-icon-setting'},
    children: [
      {
        path: "/userlist",
        hidden: true,
        component: (resolve) => require(['@/views/UserList'], resolve),
        name: '用户列表'
      },
      {
        path: "/log",
        hidden: true,
        component: (resolve) => require(['@/views/LogShow'], resolve),
        name: '登录日志管理'
      },
      {
        path: "/backup",
        hidden: true,
        component: (resolve) => require(['@/views/Backup'], resolve),
        name: '数据备份'
      },
      {
        path: "ha",
        hidden: true,
        component: (resolve) => require(['@/views/HaDemo'], resolve),
        name: '高可用演练'
      }
    ]
  },
]

const router = new VueRouter({
  mode: 'hash',
  routes
})

router.beforeEach((to, from, next) => {
  // console.log(to, from, next)
  /* 放行登录请求 */
  // if (to.path === '/login') return next()
  // /* 除登录以外的请求，先判断是否携带token， */
  // let token = window.sessionStorage.getItem("token")
  // /* 必须先登录 */
  // if (!token) return next('/login')
  /* 已登录过则放行 */
  next()
})

export default router
