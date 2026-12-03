import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

// Tauri 开发时前端跑在 1420，Rust 侧 devUrl 指向它。
// strictPort：端口被占用就报错，别悄悄换一个 —— 换了 Rust 那边连不上，
// 表现为白屏，查起来要绕一圈。
export default defineConfig({
  plugins: [svelte()],
  clearScreen: false,
  server: {
    port: 1420,
    strictPort: true,
    watch: {
      ignored: ['**/src-tauri/**', '**/resources/**']
    }
  },
  build: {
    target: 'safari15',
    minify: 'esbuild',
    sourcemap: false
  }
});
