import { useState } from 'react'
import Button from './Button.jsx'

const FILTERS = ['全部', '急單', '待付款']
const BADGE = { urgent: '急單', wait: '待付款', paid: '已付款' }

export default function OrdersPanel({ orders }) {
  const [filter, setFilter] = useState('全部')

  return (
    <section className="panel">
      <div className="panel-head">
        <h2 className="panel-title">待出貨訂單</h2>
        <div className="chips">
          {FILTERS.map((item) => (
            <button
              key={item}
              className={item === filter ? 'chip is-on' : 'chip'}
              onClick={() => setFilter(item)}
            >
              {item}
            </button>
          ))}
        </div>
      </div>

      <table className="table">
        <thead>
          <tr>
            <th className="col-id">訂單編號</th>
            <th>客戶</th>
            <th className="col-num">金額</th>
            <th>狀態</th>
            <th>落單時間</th>
          </tr>
        </thead>
        <tbody>
          {orders.map((order) => (
            <tr key={order.id}>
              <td className="mono">{order.id}</td>
              <td>{order.customer}</td>
              <td className="mono col-num">{order.amount}</td>
              <td>
                <span className={`badge badge-${order.status}`}>{BADGE[order.status]}</span>
              </td>
              <td className="muted">{order.time}</td>
            </tr>
          ))}
        </tbody>
      </table>

      <div className="panel-foot">
        <span className="muted">顯示 4 / 23 張</span>
        <Button variant="ghost" size="sm">
          載入更多
        </Button>
      </div>
    </section>
  )
}
