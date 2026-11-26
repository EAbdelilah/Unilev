'use client';

import Link from 'next/link';
import { ConnectButton } from '@/components/ConnectButton';
import { FeeManager } from '@/components/FeeManager';
import { ProtocolBalances } from '@/components/ProtocolBalances';

export default function RevenuePage() {
    return (
        <main className="min-h-screen p-6 text-white max-w-[1200px] mx-auto">
            <header className="flex justify-between items-center mb-8 glass-panel p-4">
                <div className="flex items-center gap-3">
                    <Link href="/" className="hover:opacity-80 transition-opacity">
                        <img src="/logo.png" alt="Eswap" className="rounded-full bg-white/5 border border-white/10 p-1" style={{ width: '40px', height: '40px' }} />
                    </Link>
                    <h1 className="text-2xl font-bold bg-clip-text text-transparent bg-gradient-to-r from-purple-400 to-cyan-400 tracking-wider border-l border-white/20 pl-4 ml-1">
                        Protocol Revenue
                    </h1>
                </div>
                <div className="flex items-center gap-4">
                    <Link href="/" className="text-sm text-gray-400 hover:text-white">← Home</Link>
                    <ConnectButton />
                </div>
            </header>

            <div className="grid grid-cols-1 gap-6">
                <ProtocolBalances />
                <FeeManager />
            </div>
        </main>
    );
}
