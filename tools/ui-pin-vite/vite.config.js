import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import { stamp } from './plugins/stamp.js'
import { bridge } from './plugins/bridge.js'

const root = process.cwd()

export default defineConfig({
  publicDir: false,
  plugins: [stamp({ root }), react(), bridge({ root })],
  server: {
    port: 5273,
    strictPort: false,
    open: false,
  },
})
