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
} as const;

export type IconName = keyof typeof PATHS;

export function Icon({ name, small, className = "" }: { name: IconName; small?: boolean; className?: string }) {
  return (
    <svg className={`i ${small ? "s" : ""} ${className}`} viewBox="0 0 16 16" aria-hidden="true">
      {PATHS[name]}
    </svg>
  );
}
