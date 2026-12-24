-- | Finding the repository, and turning the paths agents give us into the form
-- git uses: relative to the repository's root, with forward slashes.
module ClaudeCollab.Paths
  ( repoRoot
  , toRepoPath
  , normalizeSlashes
  ) where

import System.Directory (canonicalizePath, getCurrentDirectory)
import System.Exit (ExitCode(..))
import System.FilePath (isRelative, makeRelative, takeDirectory, takeFileName, (</>))
import System.Process (readProcessWithExitCode)

-- | The root of the repository we're in, or the current directory outside one.
repoRoot :: IO FilePath
repoRoot = do
  (code, out, _) <- readProcessWithExitCode "git" ["rev-parse", "--show-toplevel"] ""
  case (code, lines out) of
    (ExitSuccess, (root:_)) | not (null root) -> canonicalizePath root
    _ -> getCurrentDirectory >>= canonicalizePath

-- | A path (absolute, or relative to @cwd@) relative to @root@. A path outside
-- the root stays absolute. Only the folder is resolved, so a symbolic link in
-- the repository is itself, not the file it points at.
toRepoPath :: FilePath -> FilePath -> FilePath -> IO FilePath
toRepoPath root cwd path = do
  let full = if isRelative path then cwd </> path else path
  dir <- canonicalizePath (takeDirectory full)
  pure (normalizeSlashes (makeRelative root (dir </> takeFileName full)))

-- | Normalize path separators to forward slashes
normalizeSlashes :: FilePath -> FilePath
normalizeSlashes = map (\c -> if c == '\\' then '/' else c)
