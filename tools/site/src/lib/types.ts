export type BenchMode = 'interpreted' | 'native';

export interface BenchRow {
	id: string;
	label: string;
	category: 'immediate' | 'deferred' | 'lifecycle' | 'helpers';
	interpBefore: number;
	interpAfter: number;
	interpSpeedup: number;
	nativeBefore: number;
	nativeAfter: number;
	nativeSpeedup: number;
}

export interface CsvDownload {
	filename: string;
	href: string;
	label: string;
	description: string;
	rows: number;
	bytes: number;
}

export interface BenchmarksData {
	version: string;
	repoUrl: string;
	rounds: number;
	rows: BenchRow[];
	downloads: CsvDownload[];
}

export interface QuickStartTab {
	id: string;
	label: string;
	title: string;
	code: string;
}

export interface QuickStartData {
	tabs: QuickStartTab[];
	lead: string;
}
