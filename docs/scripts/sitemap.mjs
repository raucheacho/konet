// Writes out/sitemap.xml from the exported pages, using the canonical URL each
// page declares, so the two can never disagree.
import { readdirSync, readFileSync, writeFileSync } from 'node:fs'

const urls = readdirSync('out', { recursive: true })
  .filter((file) => file.endsWith('.html') && file !== '404.html')
  .map((file) => {
    const url = readFileSync(`out/${file}`, 'utf8').match(/<link rel="canonical" href="([^"]+)"/)?.[1]
    if (!url) throw new Error(`no canonical URL in out/${file}`)
    return url
  })
  .sort()

writeFileSync(
  'out/sitemap.xml',
  `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
${urls.map((url) => `  <url><loc>${url}</loc></url>`).join('\n')}
</urlset>
`,
)
console.log(`sitemap.xml: ${urls.length} pages`)
