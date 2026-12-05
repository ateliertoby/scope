import { createRoot } from 'react-dom/client'
import App from './App.jsx'
import './styles.css'

createRoot(document.getElementById('root')).render(<App />)

if (import.meta.env.DEV) {
  import('./dev/overlay.jsx')
}
