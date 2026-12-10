import { OtoLogo } from "@/components/OtoLogo";
import { SITE } from "@/lib/links";

const ICON_PROPS = {
  width: 17,
  height: 17,
  viewBox: "0 0 16 16",
  fill: "none",
  stroke: "currentColor",
  strokeWidth: 1.4,
  strokeLinecap: "round" as const,
  strokeLinejoin: "round" as const,
  "aria-hidden": true,
};

const FEATURES = [
  {
    title: "Hold to talk",
    description: "Speak into any Mac app.",
    icon: (
      <svg {...ICON_PROPS}>
        <rect x="2" y="4.5" width="12" height="7" rx="2" />
        <path d="M5 8h6" />
      </svg>
    ),
  },
  {
    title: "Cohere Transcribe 2 Nano",
    description: "14-language model on Apple Neural Engine.",
    icon: (
      <svg {...ICON_PROPS}>
        <rect x="4.5" y="4.5" width="7" height="7" rx="1.4" />
        <path d="M6.5 2v2.5M9.5 2v2.5M6.5 11.5V14M9.5 11.5V14M2 6.5h2.5M2 9.5h2.5M11.5 6.5H14M11.5 9.5H14" />
      </svg>
    ),
  },
  {
    title: "Local AI cleanup",
    description: "Strips filler words on-device.",
    icon: (
      <svg {...ICON_PROPS}>
        <path d="M8 2.2l1.2 3.4 3.4 1.2-3.4 1.2L8 11.4 6.8 8 3.4 6.8l3.4-1.2L8 2.2z" />
        <path d="M12.5 10.5l.5 1.4 1.4.5-1.4.5-.5 1.4-.5-1.4-1.4-.5 1.4-.5.5-1.4z" />
      </svg>
    ),
  },
  {
    title: "100% offline",
    description: "Zero cloud. Zero subscriptions.",
    icon: (
      <svg {...ICON_PROPS}>
        <rect x="3.5" y="7.5" width="9" height="6" rx="1.5" />
        <path d="M5.5 7.5V5.3a2.5 2.5 0 0 1 5 0v2.2" />
      </svg>
    ),
  },
  {
    title: "Never loses words",
    description: "Catches text with no box focused.",
    icon: (
      <svg {...ICON_PROPS}>
        <rect x="3" y="2.5" width="10" height="11" rx="1.8" />
        <path d="M5.5 6h5M5.5 8.5h5M5.5 11h3" />
      </svg>
    ),
  },
  {
    title: "Custom dictionary",
    description: "Exact spelling for your terms.",
    icon: (
      <svg {...ICON_PROPS}>
        <path d="M3.5 3h7.5a1.5 1.5 0 0 1 1.5 1.5v8.5H5a1.5 1.5 0 0 0-1.5 1.5V3z" />
        <path d="M3.5 11.5h9" />
      </svg>
    ),
  },
] as const;

export default function Home() {
  return (
    <div
      id="top"
      className="flex min-h-[100dvh] flex-col justify-between bg-white text-[#111111]"
    >
      {/* Header + Hero */}
      <div className="mx-auto w-full max-w-[1280px] px-6 pt-8 sm:px-8 sm:pt-10">
        <header className="flex items-center">
          <a
            href="#top"
            className="inline-flex items-center gap-2.5 text-[#111111] transition-opacity duration-150 hover:opacity-70"
            aria-label="Oto home"
          >
            <OtoLogo size={32} />
            <span className="text-[16px] font-medium tracking-[-0.015em]">
              {SITE.name}
            </span>
          </a>
        </header>

        <section
          aria-labelledby="landing-title"
          className="mt-16 max-w-[460px] sm:mt-20"
        >
          <h1
            id="landing-title"
            className="text-balance text-[22px] font-medium leading-[1.2] tracking-[-0.02em] text-[#111111]"
          >
            Mac dictation without the subscription or cloud.
          </h1>
          <p className="mt-2 text-pretty text-[22px] font-normal leading-[1.2] tracking-[-0.02em] text-[#767676]">
            Native Apple Speech and local AI cleanup, built for Apple Silicon.
          </p>

          <nav
            aria-label="Get Oto"
            className="mt-[38px] flex flex-wrap items-center gap-3"
          >
            <a
              href={SITE.downloadUrl}
              className="inline-flex h-10 items-center gap-2 rounded-full bg-[#111111] px-5 text-[14px] font-medium leading-none text-white transition-all duration-150 ease-out hover:bg-[#262629] active:scale-[0.97]"
            >
              <svg
                width="13"
                height="15"
                viewBox="0 0 14 17"
                fill="currentColor"
                aria-hidden="true"
                className="-translate-y-[1px]"
              >
                <path d="M11.6 9.02c-.02-1.93 1.58-2.86 1.65-2.9-.9-1.32-2.3-1.5-2.8-1.52-1.19-.12-2.33.7-2.94.7-.61 0-1.54-.68-2.54-.66-1.3.02-2.5.76-3.17 1.93-1.36 2.35-.35 5.83.97 7.74.65.93 1.41 1.98 2.42 1.94.97-.04 1.34-.63 2.52-.63 1.17 0 1.51.63 2.53.61 1.05-.02 1.71-.95 2.35-1.89.74-1.08 1.05-2.13 1.06-2.19-.02-.01-2.03-.78-2.05-3.13zM9.67 3.33c.54-.65.9-1.56.8-2.46-.77.03-1.71.51-2.26 1.16-.49.57-.93 1.49-.81 2.37.86.07 1.74-.43 2.27-1.07z" />
              </svg>
              <span>Download for Mac</span>
            </a>

            <a
              href={SITE.githubUrl}
              target="_blank"
              rel="noopener noreferrer"
              className="inline-flex h-10 items-center rounded-full bg-[#F0F0F0] px-4.5 text-[14px] font-medium leading-none text-[#111111] transition-all duration-150 ease-out hover:bg-[#E6E6E6] active:scale-[0.97]"
            >
              GitHub
            </a>
          </nav>
        </section>
      </div>

      {/* Borderless 3x2 Feature Grid */}
      <main
        id="features"
        className="mx-auto w-full max-w-[1280px] px-6 py-16 sm:px-8 sm:py-20"
      >
        <div className="grid grid-cols-1 gap-x-10 gap-y-12 sm:grid-cols-2 sm:gap-y-14 lg:grid-cols-3 lg:gap-x-14">
          {FEATURES.map((feature) => (
            <article key={feature.title}>
              <div className="text-[#111111]">{feature.icon}</div>
              <h2 className="mt-3 text-[15px] font-medium leading-[1.35] tracking-[-0.01em] text-[#111111]">
                {feature.title}
              </h2>
              <p className="mt-1 text-[14px] leading-[1.45] text-[#767676]">
                {feature.description}
              </p>
            </article>
          ))}
        </div>
      </main>

      {/* Pure Single-Line Footer */}
      <footer
        aria-label="Site footer"
        className="mx-auto w-full max-w-[1280px] px-6 py-8 sm:px-8"
      >
        <div className="flex flex-wrap items-center justify-between gap-4">
          <a
            href="#top"
            className="inline-flex items-center gap-2 text-[14px] font-medium text-[#111111] transition-opacity duration-150 hover:opacity-75"
          >
            <OtoLogo size={20} />
            <span>{SITE.name}</span>
          </a>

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
              href={SITE.releasesUrl}
              target="_blank"
              rel="noopener noreferrer"
              className="text-[13.5px] leading-[1.4] text-[#767676] transition-colors duration-150 hover:text-[#111111]"
            >
              Releases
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
