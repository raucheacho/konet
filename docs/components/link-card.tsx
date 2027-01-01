import type { ReactNode } from 'react'
import Link from 'next/link'

// Nextra's own <Card> only renders its children when it has an image, so the
// description under the title never reached the page.
export function LinkCard({ title, href, children }: { title: string; href: string; children: ReactNode }) {
  return (
    <Link href={href} className="link-card">
      <div className="link-card-title">{title}</div>
      <div className="link-card-body">{children}</div>
    </Link>
  )
}
