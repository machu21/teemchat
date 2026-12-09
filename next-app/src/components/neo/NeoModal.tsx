import React, { useEffect } from 'react';
import styles from './NeoModal.module.css';
import { NeoCard } from './NeoCard';
import { AppIcon } from '@/components/icons/AppIcon';

interface NeoModalProps {
  isOpen: boolean;
  onClose: () => void;
  title: string;
  children: React.ReactNode;
  maxWidth?: string;
  /**
   * Blur what's behind the overlay. Turn it off over the live game canvas: the
   * browser re-blurs every frame there, which costs a lot of frame rate.
   */
  blurBackdrop?: boolean;
}

export const NeoModal: React.FC<NeoModalProps> = ({
  isOpen,
  onClose,
  title,
  children,
  maxWidth = '500px',
  blurBackdrop = true,
}) => {
  useEffect(() => {
    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    if (isOpen) {
      document.body.style.overflow = 'hidden';
      window.addEventListener('keydown', handleKeyDown);
    }
    return () => {
      document.body.style.overflow = 'auto';
      window.removeEventListener('keydown', handleKeyDown);
    };
  }, [isOpen, onClose]);

  if (!isOpen) return null;

  return (
    <div
      className={`${styles.overlay} ${blurBackdrop ? styles.overlayBlur : styles.overlaySolid}`}
      onClick={onClose}
    >
      <div
        className={styles.modalContainer}
        role="dialog"
        aria-modal="true"
        aria-label={title}
        style={{ maxWidth }}
        onClick={(e) => e.stopPropagation()}
      >
        <NeoCard className={styles.modalCard}>
          <div className={styles.header}>
            <h2 className={styles.title}>{title}</h2>
            <button className={styles.closeBtn} onClick={onClose} aria-label="Close modal">
              <AppIcon name="close" />
            </button>
          </div>
          <div className={styles.content}>{children}</div>
        </NeoCard>
      </div>
    </div>
  );
};
