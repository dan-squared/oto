import type { Metadata } from "next";
import Link from "next/link";
import { OtoLogo } from "@/components/OtoLogo";
import { CHANGELOG } from "@/lib/changelog";
import { SITE } from "@/lib/links";

export const metadata: Metadata = {
  title: "Changelog — Oto",
  description: "Release notes for Oto for Mac.",
  alternates: {
    canonical: "/changelog",
  },
  openGraph: {
    url: "/changelog",
    title: "Changelog — Oto",
    description: "Release notes for Oto for Mac.",
  },
};

export default function ChangelogPage() {
  return (
    <div className="flex min-h-[100dvh] flex-col justify-between bg-white text-[#111111] antialiased">
      <main className="mx-auto w-full max-w-2xl px-5 pt-14 pb-24 sm:px-6 sm:pt-20 sm:pb-32">
        <div className="flex flex-col gap-12 sm:gap-14">
          <div className="flex w-fit">
            <Link
              href="/"
              aria-label="Back to Oto home"
              className="inline-flex items-center transition-opacity duration-150 hover:opacity-70"
            >
              <OtoLogo size={26} />
            </Link>
          </div>

          <div className="flex flex-col gap-8">
            <header className="flex flex-col gap-1.5">
              <h1 className="text-[15px] font-medium leading-[1.5] text-[#111111]">
                Changelog
              </h1>
              <p className="text-[15px] leading-[1.5] text-[#888888]">
                Release notes for Oto.
              </p>
            </header>

            <div className="flex flex-col gap-7 sm:gap-8">
              {CHANGELOG.map((release) => (
                <article key={release.tag} className="flex flex-col gap-2.5">
                  <h2 className="text-[15px] font-medium leading-[1.5] text-[#111111]">
                    <a
                      href={release.url}
                      target="_blank"
                      rel="noopener noreferrer"
                      className="group inline-flex items-center gap-1.5 text-[#111111] transition-opacity duration-150 hover:opacity-65"
                    >
                      <span>{release.version}</span>
                      <span
                        aria-hidden="true"
                        className="text-[12px] text-[#888888] opacity-0 transition-opacity duration-150 group-hover:opacity-100"
                      >
                        ↗
                      </span>
                    </a>
                  </h2>

                  <ul className="flex flex-col gap-1.5 pl-4 sm:pl-5">
                    {release.changes.map((item) => (
                      <li
                        key={item}
                        className="text-[15px] leading-[1.55] text-[#888888]"
                      >
                        {item}
                      </li>
                    ))}
                  </ul>
                </article>
              ))}
            </div>
          </div>
        </div>
      </main>

      <footer
        aria-label="Site footer"
        className="mx-auto w-full max-w-2xl px-5 py-8 sm:px-6"
      >
        <div className="flex flex-wrap items-center justify-between gap-4">
          <Link
            href="/"
            className="inline-flex items-center gap-2 text-[14px] font-medium text-[#111111] transition-opacity duration-150 hover:opacity-75"
          >
            <OtoLogo size={20} />
            <span>{SITE.name}</span>
          </Link>

          <nav aria-label="Footer links" className="flex flex-wrap items-center gap-6">
            <a
              href={SITE.downloadUrl}
              className="text-[13.5px] leading-[1.4] text-[#767676] transition-colors duration-150 hover:text-[#111111]"
            >
              Download
            </a>
            <a
              href={SITE.githubUrl}
              target="_blank"
              rel="noopener noreferrer"
              className="text-[13.5px] leading-[1.4] text-[#767676] transition-colors duration-150 hover:text-[#111111]"
            >
              GitHub
            </a>
            <a
              href={SITE.issuesUrl}
              target="_blank"
              rel="noopener noreferrer"
              className="text-[13.5px] leading-[1.4] text-[#767676] transition-colors duration-150 hover:text-[#111111]"
            >
              Feedback
            </a>
          </nav>
        </div>
      </footer>
    </div>
  );
}
