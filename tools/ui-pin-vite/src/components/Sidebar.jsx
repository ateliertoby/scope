const NAV = ['訂單', '出貨', '庫存', '客戶', '報表']

export default function Sidebar() {
  return (
    <aside className="sidebar">
      <div className="brand">
        <span className="brand-dot" />
        <span className="brand-name">Wadhsons</span>
      </div>

      <nav className="nav">
        {NAV.map((item, i) => (
          <a key={item} className={i === 0 ? 'nav-item is-active' : 'nav-item'} href="#">
            {item}
          </a>
        ))}
      </nav>

      <div className="side-foot">
        <span className="avatar">TP</span>
        <span>toby.pang</span>
      </div>
    </aside>
  )
}
