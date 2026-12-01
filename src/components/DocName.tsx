import React, { createContext, useContext, useMemo } from 'react';
import type { DocumentSummary } from '../types/kys';

// Doküman kodu -> adı. App sağlar; kodun geçtiği her ekran adı buradan okur.
const DocNamesContext = createContext<Record<string, string>>({});

export const DocNamesProvider: React.FC<{ documents: DocumentSummary[]; children: React.ReactNode }> = ({
  documents,
  children,
}) => {
  const names = useMemo(() => {
    const m: Record<string, string> = {};
    documents.forEach((d) => {
      if (d.code && d.title) m[d.code] = d.title;
    });
    return m;
  }, [documents]);
  return <DocNamesContext.Provider value={names}>{children}</DocNamesContext.Provider>;
};

export const useDocName = (code?: string | null): string | undefined => {
  const names = useContext(DocNamesContext);
  return code ? names[code] : undefined;
};

/** Öneri 2: kodun yanında soluk, kısaltılmış ad (tam ad üzerine gelince). */
export const DocNameInline: React.FC<{ code?: string | null }> = ({ code }) => {
  const name = useDocName(code);
  if (!name) return null;
  return (
    <span className="kys-doc-name-inline" title={name}>
      {name}
    </span>
  );
};

const escapeRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** Öneri 1: serbest metinde geçen doküman kodlarının üzerine gelince ad çıkar. */
export const DocText: React.FC<{ text?: string | null }> = ({ text }) => {
  const names = useContext(DocNamesContext);
  const pattern = useMemo(() => {
    const codes = Object.keys(names).sort((a, b) => b.length - a.length);
    return codes.length ? new RegExp(`(${codes.map(escapeRe).join('|')})`, 'g') : null;
  }, [names]);
  if (!text) return null;
  if (!pattern) return <>{text}</>;
  return (
    <>
      {text.split(pattern).map((part, i) =>
        names[part] ? (
          <abbr key={i} className="kys-doc-name-hover" title={names[part]}>
            {part}
          </abbr>
        ) : (
          <React.Fragment key={i}>{part}</React.Fragment>
        )
      )}
    </>
  );
};
