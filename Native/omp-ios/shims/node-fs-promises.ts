import { promises } from "./node-fs";
export const {
	readFile,
	writeFile,
	mkdir,
	readdir,
	stat,
	lstat,
	access,
	unlink,
	rm,
	rename,
	appendFile,
	copyFile,
	realpath,
	mkdtemp,
	chmod,
	open,
} = promises;
export default promises;
