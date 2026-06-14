// Custom @nuxt/image provider (v2 API) for a self-hosted imgproxy + nginx stack.
//
// Drop this file into a Nuxt app at `~/providers/imgproxy.ts` and register it in
// nuxt.config.ts (see ../nuxt.config.snippet.ts). It turns NuxtImg options into an
// imgproxy URL of the form:
//
//   {baseURL}/{signature}/{processing_options}/{base64url_source}.{ext}
//   e.g.  https://img.example.com/insecure/rt:fill/w:800/h:600/q:80/aHR0c...zLmpwZw.webp
//
// Requires @nuxt/image v2 (default `defineProvider` export). For v1, export a bare
// `getImage` instead -- see https://image.nuxt.com/get-started/migration
//
// URL signing is off by default; the signature segment is the literal `insecure`.
// Signing is server-only (see signImgproxyPath).

import { joinURL } from 'ufo'
import { createOperationsGenerator, defineProvider } from '@nuxt/image/runtime'

// Set to true after configuring IMGPROXY_KEY/IMGPROXY_SALT (server-only) and
// rendering images during SSR/build. See the guard in signImgproxyPath below.
const SIGNED = false

// Map NuxtImg modifiers -> imgproxy processing options (individual-option form).
// https://docs.imgproxy.net/usage/processing
const operationsGenerator = createOperationsGenerator({
  keyMap: {
    width: 'w',
    height: 'h',
    resize: 'rt', // resizing type
    quality: 'q',
    gravity: 'g',
    dpr: 'dpr',
    background: 'bg',
  },
  valueMap: {
    // Translate sharp/NuxtImg `fit` vocabulary -> imgproxy resizing types.
    resize: {
      cover: 'fill',
      contain: 'fit',
      fill: 'force',
      inside: 'fit',
      outside: 'fill',
      // imgproxy-native values pass straight through
      fit: 'fit',
      force: 'force',
      auto: 'auto',
    },
  },
  joinWith: '/',
  formatter: (key: string, value: string) => `${key}:${value}`,
})

// UTF-8 safe base64url, works in both the Nitro server and the browser.
function base64url(input: string): string {
  let b64: string
  if (typeof Buffer !== 'undefined') {
    b64 = Buffer.from(input, 'utf-8').toString('base64')
  } else {
    b64 = btoa(unescape(encodeURIComponent(input)))
  }
  return b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

export default defineProvider<{ baseURL?: string }>({
  getImage(src, { modifiers = {}, baseURL = '' }) {
    // Pull out the bits that aren't plain processing options.
    const { format, fit, ...rest } = modifiers as Record<string, any>

    const operations = operationsGenerator({
      ...rest,
      // NuxtImg exposes `fit`; imgproxy calls it the resizing type (`rt`).
      resize: fit ?? rest.resize,
    })

    const ext = format ? `.${format}` : ''
    const encoded = base64url(src)

    // [signature]/[processing options]/[base64url source].[ext]
    const tail = joinURL(operations || '', `${encoded}${ext}`)
    const signature = SIGNED ? signImgproxyPath(`/${tail}`) : 'insecure'

    return {
      url: joinURL(baseURL, '/', signature, tail),
    }
  },
})

// ---------------------------------------------------------------------------
// Signing is server-only. @nuxt/image providers can execute in the browser for
// client-rendered images, so signing must never happen there -- it would ship
// the key/salt to the client. Keep secrets in server-only runtimeConfig (NOT
// public) and ensure signed images are generated during SSR/build.
//
// To enable:
//   1) set IMGPROXY_KEY / IMGPROXY_SALT (hex) on the server
//   2) expose them via runtimeConfig (server-only), e.g.
//        runtimeConfig: { imgproxyKey: '', imgproxySalt: '' }   // .env: NUXT_IMGPROXY_KEY/SALT
//   3) uncomment the crypto implementation and set SIGNED = true
//
// import { createHmac } from 'node:crypto'
// function signImgproxyPath(path: string): string {
//   if (!import.meta.server) {
//     throw new Error('imgproxy URL signing must run server-side only')
//   }
//   const { imgproxyKey, imgproxySalt } = useRuntimeConfig()
//   const key = Buffer.from(imgproxyKey, 'hex')
//   const salt = Buffer.from(imgproxySalt, 'hex')
//   const hmac = createHmac('sha256', key).update(salt).update(path).digest('base64')
//   return hmac.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
// }
function signImgproxyPath(_path: string): string {
  throw new Error('URL signing is not implemented. See providers/imgproxy.ts.')
}
