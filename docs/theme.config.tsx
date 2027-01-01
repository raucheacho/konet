import type { ComponentProps } from 'react'
import { useRouter } from 'next/router'
import { DocsThemeConfig, useConfig } from 'nextra-theme-docs'
import { SITE_URL } from './site'

const config: DocsThemeConfig = {
  // The gradient lives in styles.css so it can differ per theme — the dark
  // ramp washes out on white.
  logo: <span className="konet-logo">Konet</span>,
  project: {
    link: 'https://github.com/raucheacho/konet',
  },
  docsRepositoryBase: 'https://github.com/raucheacho/konet/tree/main/docs',
  footer: {
    text: 'Konet Docs — MIT License',
  },
  useNextSeoProps() {
    const { pathname } = useRouter()
    const isHome = pathname === '/'
    const url = SITE_URL + pathname
    return {
      titleTemplate: isHome ? '%s' : '%s – Konet',
      canonical: url,
      openGraph: {
        type: 'website',
        siteName: 'Konet',
        url,
        images: [
          {
            url: `${SITE_URL}/og.png`,
            width: 1200,
            height: 630,
            alt: 'Konet, self-hosted realtime engine',
          },
        ],
      },
      twitter: { cardType: 'summary_large_image' },
    }
  },
  head: function Head() {
    const { basePath, pathname } = useRouter()
    const { frontMatter } = useConfig()
    return (
      <>
        <link rel="icon" href={`${basePath}/favicon.svg`} type="image/svg+xml" />
        <link rel="apple-touch-icon" href={`${basePath}/apple-touch-icon.png`} />
        <link rel="preconnect" href="https://fonts.googleapis.com" />
        <link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&family=JetBrains+Mono:wght@400;500;700&display=swap" rel="stylesheet" />
        {pathname === '/' && (
          <script
            type="application/ld+json"
            dangerouslySetInnerHTML={{
              __html: JSON.stringify({
                '@context': 'https://schema.org',
                '@type': 'SoftwareApplication',
                name: 'Konet',
                url: SITE_URL,
                description: frontMatter.description,
                applicationCategory: 'DeveloperApplication',
                operatingSystem: 'Linux, macOS, Windows',
                license: 'https://opensource.org/licenses/MIT',
                sameAs: ['https://github.com/raucheacho/konet'],
                offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD' },
              }),
            }}
          />
        )}
      </>
    )
  },
  components: {
    table: (props: ComponentProps<'table'>) => (
      <div className="table-scroll">
        <table {...props} />
      </div>
    ),
  },
  primaryHue: 252,
  primarySaturation: 90,
  sidebar: {
    defaultMenuCollapseLevel: 1,
  },
  darkMode: true,
}

export default config
