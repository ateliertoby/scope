import Sidebar from './components/Sidebar.jsx'
import Topbar from './components/Topbar.jsx'
import Stats from './components/Stats.jsx'
import OrdersPanel from './components/OrdersPanel.jsx'

const ORDERS = [
  { id: 'WG1072', customer: 'Ganesh Trading', amount: '$4,280', status: 'urgent', time: '今日 09:12' },
  { id: 'WG1071', customer: 'Hoi Cheung Ltd', amount: '$12,900', status: 'wait', time: '今日 08:47' },
  { id: 'WG1070', customer: 'Sunrise Paper', amount: '$760', status: 'paid', time: '昨日 17:30' },
  { id: 'WG1069', customer: 'Kowloon Supply', amount: '$2,140', status: 'paid', time: '昨日 15:02' },
]

export default function App() {
  return (
    <div className="app">
      <Sidebar />
      <main className="main">
        <Topbar />
        <Stats />
        <OrdersPanel orders={ORDERS} />
      </main>
    </div>
  )
}
