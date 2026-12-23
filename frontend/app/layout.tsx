import type { Metadata } from "next";
import { Geist, Geist_Mono } from "next/font/google";
import "./globals.css";

const geistSans = Geist({
  variable: "--font-geist-sans",
  subsets: ["latin"],
});

const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

export const metadata: Metadata = {
  title: {
    default: "Pranexa — Understand everything",
    template: "%s | Pranexa",
  },
  description:
    "Pranexa is an AI learning assistant that makes difficult topics easy to understand with clear, step-by-step explanations.",
  applicationName: "Pranexa",
  openGraph: {
    title: "Pranexa — Understand everything",
    description:
      "An AI learning assistant that makes difficult topics easy to understand.",
    siteName: "Pranexa",
    type: "website",
  },
};

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    <html
      lang="en"
      className={`${geistSans.variable} ${geistMono.variable} h-full antialiased`}
    >
      <body className="min-h-full flex flex-col">{children}</body>
    </html>
  );
}
