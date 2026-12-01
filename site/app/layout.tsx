import type { Metadata } from "next";
import { Inter } from "next/font/google";
import "./globals.css";

const inter = Inter({
  subsets: ["latin"],
  weight: ["400", "500", "600"],
  variable: "--font-inter",
  display: "swap",
});

export const metadata: Metadata = {
  metadataBase: new URL("https://oto.dani.et"),
  title: "Oto: Mac dictation without the subscription",
  description:
    "Hold Right Option, speak naturally, and let go. Native Apple Speech and local AI cleanup on Apple Silicon. Free, open source, and never touches the cloud.",
  applicationName: "Oto",
  alternates: {
    canonical: "/",
  },
  openGraph: {
    url: "/",
    title: "Oto: Mac dictation without the subscription",
    description:
      "Hold Right Option, speak naturally, and let go. Native Apple Speech and local AI cleanup on Apple Silicon. Free, open source, and never touches the cloud.",
    siteName: "Oto",
    type: "website",
    locale: "en_US",
    images: [
      {
        url: "/og.png",
        width: 1200,
        height: 630,
        alt: "Oto for Mac",
        type: "image/png",
      },
    ],
  },
  twitter: {
    card: "summary_large_image",
    title: "Oto: Mac dictation without the subscription",
    description:
      "Hold Right Option, speak naturally, and let go. Native Apple Speech and local AI cleanup on Apple Silicon. Free, open source, and never touches the cloud.",
    images: ["/og.png"],
  },
};

export default function RootLayout({
  children,
}: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="en" className={inter.variable}>
      <body className="font-sans bg-white text-[#111111] text-[15px] antialiased selection:bg-[#111111] selection:text-white">
        {children}
      </body>
    </html>
  );
}
