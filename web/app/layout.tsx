import type { Metadata } from 'next';
import './globals.css';
import "./schematic/styles.css";
export const metadata: Metadata = {
  title: 'vFrame / frame playground',
  icons: { icon: '/favicon.svg' },
  description:
    'Compose, reorder and execute frame transactions on Ethereum Sepolia.',
};
export default function RootLayout({
  children,
}: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="en" data-density="demo">
      <body>
        <div id="app">{children}</div>
      </body>
    </html>
  );
}
