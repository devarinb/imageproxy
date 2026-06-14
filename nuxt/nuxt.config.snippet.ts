// Snippet — merge this into your Nuxt app's nuxt.config.ts.
// (Not a standalone file; it shows how to register the custom imgproxy provider.)

export default defineNuxtConfig({
  modules: ['@nuxt/image'],

  image: {
    providers: {
      imgproxy: {
        // Path to the provider file copied into the app (see ./providers/imgproxy.ts).
        provider: '~/providers/imgproxy.ts',
        options: {
          // Public URL of the image service (the nginx host).
          // Dev:  http://localhost:8080
          // Prod: https://img.example.com
          baseURL: process.env.NUXT_IMG_BASE_URL || 'http://localhost:8080',
        },
      },
    },

    // Do NOT set `provider: 'imgproxy'` globally unless EVERY <NuxtImg> src is an
    // absolute URL under IMGPROXY_ALLOWED_SOURCES. A global default would route
    // local /public images (relative paths) through imgproxy too, and they'd be
    // rejected by the allowlist. Opt in per-image with provider="imgproxy" instead.
  },
})

// Usage in templates (opt in per image):
//
//   <NuxtImg
//     provider="imgproxy"
//     src="https://cdn.example.com/photos/a.jpg"
//     width="800"
//     height="600"
//     fit="cover"
//     format="webp"
//     quality="80"
//   />
//
// Note: `src` must start with one of the prefixes in IMGPROXY_ALLOWED_SOURCES,
// otherwise the image service rejects it.
