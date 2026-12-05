import Button from './Button.jsx'

export default function Topbar() {
  return (
    <header className="topbar">
      <h1 className="page-title">訂單工作台</h1>

      <label className="search">
        <input type="search" placeholder="搜尋訂單編號 / 客戶…" />
      </label>

      <Button>新增訂單</Button>
    </header>
  )
}
