// The icons of Helyx: 16 px line icons with a 1.5 px stroke and round ends
// (`DESIGN.md`, Shapes). A contribution names an icon; it does not draw one.

const PATHS = {
  search: <><circle cx="7" cy="7" r="4.25" /><path d="M10.2 10.2 13.5 13.5" /></>,
  plus: <path d="M8 3.25v9.5M3.25 8h9.5" />,
  folderPlus: <path d="M2 4.5A1.5 1.5 0 0 1 3.5 3h2.6l1.4 1.5h5A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5zM8 7.25v3.5M6.25 9h3.5" />,
  chevR: <path d="M6 3.5 10.5 8 6 12.5" />,
  chevD: <path d="M3.5 6 8 10.5 12.5 6" />,
  sidebar: <><rect x="2" y="3" width="12" height="10" rx="2" /><path d="M6 3v10" /></>,
  panel: <><rect x="2" y="3" width="12" height="10" rx="2" /><path d="M10 3v10" /></>,
  compose: <><path d="M7.5 3h-3A1.5 1.5 0 0 0 3 4.5v7A1.5 1.5 0 0 0 4.5 13h7a1.5 1.5 0 0 0 1.5-1.5v-3" /><path d="M11.4 2.7a1.3 1.3 0 0 1 1.9 1.9L8.4 9.5 6 10l.5-2.4z" /></>,
  sliders: <><path d="M2.5 5h5M11 5h2.5M2.5 11h2M8.5 11h5" /><circle cx="9.25" cy="5" r="1.6" /><circle cx="6.25" cy="11" r="1.6" /></>,
  x: <path d="M4 4l8 8M12 4l-8 8" />,
  up: <path d="M8 12.75V3.5M4 7.5l4-4 4 4" />,
  stop: <rect x="4.5" y="4.5" width="7" height="7" rx="1.5" fill="currentColor" stroke="none" />,
  check: <path d="M3.5 8.5 6.5 11.5 12.5 4.5" />,
  pin: <path d="M6 2.5h4l-.5 4 2 2.5h-7l2-2.5zM8 9v4.5" />,
  clock: <><circle cx="8" cy="8" r="5.5" /><path d="M8 5v3.2l2 1.3" /></>,
  settle: <><circle cx="8" cy="8" r="5.5" /><path d="M5.5 8.2 7.3 10l3.3-3.8" /></>,
  branch: <><circle cx="4.5" cy="4" r="1.5" /><circle cx="4.5" cy="12" r="1.5" /><circle cx="11.5" cy="5.5" r="1.5" /><path d="M4.5 5.5v5M11.5 7v.5A2.5 2.5 0 0 1 9 10H4.5" /></>,
  shield: <path d="M8 2 13 4v4c0 3-2.2 5-5 6-2.8-1-5-3-5-6V4z" />,
  folder: <path d="M2 4.5A1.5 1.5 0 0 1 3.5 3h2.6l1.4 1.5h5A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5z" />,
  restore: <><path d="M3 8a5 5 0 1 0 1.6-3.7" /><path d="M3 3v3h3" /></>,
  eye: <><path d="M1.5 8s2.4-4.5 6.5-4.5S14.5 8 14.5 8s-2.4 4.5-6.5 4.5S1.5 8 1.5 8z" /><circle cx="8" cy="8" r="2" /></>,
  table: <><rect x="2" y="3" width="12" height="10" rx="2" /><path d="M2 6.5h12M6.5 6.5V13" /></>,
  diff: <path d="M5 2.75v4.5M2.75 5h4.5M9 11h4.5M12 3 4 13" />,
  list: <><path d="M6.5 4.5h7M6.5 8h7M6.5 11.5h7" /><path d="M3 4.5h.01M3 8h.01M3 11.5h.01" strokeWidth="2" /></>,
  run: <path d="M3 4.5 6.5 8 3 11.5M8.5 12h4.5" />,
  fork: <path d="M4.5 2.5v4A3.5 3.5 0 0 0 8 10h4.5M10.5 8l2 2-2 2M4.5 9v4.5" />,
  file: <path d="M4.5 2h4.5l3 3v8a1 1 0 0 1-1 1h-6.5a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1zM9 2v3h3" />,
  key: <><circle cx="5.5" cy="10.5" r="2.75" /><path d="M7.5 8.5 13 3M10.5 5.5l1.75 1.75" /></>,
  copy: <><rect x="5.5" y="5.5" width="8" height="8" rx="1.5" /><path d="M10.5 5.5v-2A1.5 1.5 0 0 0 9 2H4A1.5 1.5 0 0 0 2.5 3.5v5A1.5 1.5 0 0 0 4 10h1.5" /></>,
  archive: <><rect x="2" y="3" width="12" height="3.5" rx="1" /><path d="M3.25 6.5v5A1.5 1.5 0 0 0 4.75 13h6.5a1.5 1.5 0 0 0 1.5-1.5v-5M6.5 9.25h3" /></>,
  aside: <path d="M2.5 4.5A1.5 1.5 0 0 1 4 3h8a1.5 1.5 0 0 1 1.5 1.5v5A1.5 1.5 0 0 1 12 11H7.5l-3 2.5V11H4a1.5 1.5 0 0 1-1.5-1.5z" />,
  handoff: <path d="M2.5 5.5h9M9 3l2.5 2.5L9 8M13.5 10.5h-9M7 8l-2.5 2.5L7 13" />,
  mode: <path d="M3 4.5h10M3 8h6.5M3 11.5h8.5" />,
  // The v2 set.
  chevL: <path d="M10 3.5 5.5 8l4.5 4.5" />,
  sort: <path d="M5.25 6.25 8 3.5l2.75 2.75M5.25 9.75 8 12.5l2.75-2.75" />,
  mic: <><rect x="6" y="2" width="4" height="7.5" rx="2" /><path d="M3.75 7.5a4.25 4.25 0 0 0 8.5 0M8 11.75V14" /></>,
  server: <><rect x="2.5" y="2.5" width="11" height="4.5" rx="1.25" /><rect x="2.5" y="9" width="11" height="4.5" rx="1.25" /><path d="M5 4.75h.01M5 11.25h.01" strokeWidth="2" /></>,
  laptop: <><rect x="3" y="3" width="10" height="7.25" rx="1.25" /><path d="M1.5 12.75h13" /></>,
  star: <path d="M8 2.5 9.47 6.28 13.52 6.51 10.38 9.07 11.41 12.99 8 10.8 4.59 12.99 5.62 9.07 2.48 6.51 6.53 6.28Z" />,
  starFill: <path fill="currentColor" d="M8 2.5 9.47 6.28 13.52 6.51 10.38 9.07 11.41 12.99 8 10.8 4.59 12.99 5.62 9.07 2.48 6.51 6.53 6.28Z" />,
  shieldFill: <path fill="currentColor" d="M8 2 13 4v4c0 3-2.2 5-5 6-2.8-1-5-3-5-6V4z" />,
  filter: <path d="M2.5 4.5h11M4.5 8h7M6.5 11.5h3" />,
  phone: <><rect x="4.5" y="1.75" width="7" height="12.5" rx="1.75" /><path d="M7.25 12h1.5" /></>,
  bell: <path d="M4 11V7.5a4 4 0 0 1 8 0V11l1.25 1.5H2.75zM6.75 14h2.5" />,
  monitor: <><rect x="2" y="2.75" width="12" height="8" rx="1.5" /><path d="M5.75 13.5h4.5M8 10.75v2.75" /></>,
  contrast: <><circle cx="8" cy="8" r="5.5" /><path fill="currentColor" stroke="none" d="M8 2.5a5.5 5.5 0 0 1 0 11z" /></>,
  chart: <path d="M3.5 13V8.5M8 13V3M12.5 13V6" />,
  link: <path d="M6.75 9.25a2.75 2.75 0 0 0 3.9 0l2-2a2.75 2.75 0 0 0-3.9-3.9l-.75.75M9.25 6.75a2.75 2.75 0 0 0-3.9 0l-2 2a2.75 2.75 0 0 0 3.9 3.9l.75-.75" />,
  code: <path d="M5.5 4.5 2 8l3.5 3.5M10.5 4.5 14 8l-3.5 3.5" />,
  plug: <path d="M5.5 2v3M10.5 2v3M3.5 5h9v2.5a4.5 4.5 0 0 1-9 0zM8 12v2.5" />,
  minus: <path d="M3.5 8h9" />,
  keyboard: <><rect x="1.75" y="4" width="12.5" height="8" rx="1.5" /><path d="M4.5 6.75h.01M7 6.75h.01M9.5 6.75h.01M12 6.75h.01M5.25 9.5h5.5" strokeWidth="1.6" /></>,
  gear: <><circle cx="8" cy="8" r="2" /><path d="M6.76 3.47L7.01 1.78L8.99 1.78L9.24 3.47L10.33 3.92L11.70 2.90L13.10 4.30L12.08 5.67L12.53 6.76L14.22 7.01L14.22 8.99L12.53 9.24L12.08 10.33L13.10 11.70L11.70 13.10L10.33 12.08L9.24 12.53L8.99 14.22L7.01 14.22L6.76 12.53L5.67 12.08L4.30 13.10L2.90 11.70L3.92 10.33L3.47 9.24L1.78 8.99L1.78 7.01L3.47 6.76L3.92 5.67L2.90 4.30L4.30 2.90L5.67 3.92Z" /></>,
} as const;

export type IconName = keyof typeof PATHS;

export function Icon({ name, small, className = "" }: { name: IconName; small?: boolean; className?: string }) {
  return (
    <svg className={`i ${small ? "s" : ""} ${className}`} viewBox="0 0 16 16" aria-hidden="true">
      {PATHS[name]}
    </svg>
  );
}
