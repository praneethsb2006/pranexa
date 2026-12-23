type PranexaLogoProps = {
  className?: string;
};

export default function PranexaLogo({ className }: PranexaLogoProps) {
  return (
    <svg
      viewBox="0 0 40 40"
      className={className}
      role="img"
      aria-label="Pranexa logo"
      xmlns="http://www.w3.org/2000/svg"
    >
      <rect width="40" height="40" rx="11" fill="#6d28d9" />
      <path
        d="M14 30V10h7.2a6.3 6.3 0 0 1 0 12.6H14"
        fill="none"
        stroke="#ffffff"
        strokeWidth="3.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
      <circle cx="26.5" cy="30" r="2.2" fill="#c4b5fd" />
    </svg>
  );
}
