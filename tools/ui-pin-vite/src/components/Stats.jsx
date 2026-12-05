const CARDS = [
  { label: '今日訂單', value: '128', delta: '+12 vs 昨日', trend: 'up' },
  { label: '待出貨', value: '23', delta: '其中 4 張急單', trend: 'flat' },
  { label: '營業額', value: '$86,420', delta: '+6.4%', trend: 'up' },
]

function StatCard({ label, value, delta, trend }) {
  return (
    <article className="stat">
      <p className="stat-label">{label}</p>
      <p className="stat-value">{value}</p>
      <p className={trend === 'up' ? 'stat-delta up' : 'stat-delta'}>{delta}</p>
    </article>
  )
}

export default function Stats() {
  return (
    <section className="stats">
      {CARDS.map((card) => (
        <StatCard key={card.label} {...card} />
      ))}
    </section>
  )
}
