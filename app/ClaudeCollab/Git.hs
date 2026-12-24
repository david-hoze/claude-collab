module ClaudeCollab.Git
  ( gitStatus
  , gitAdd
  , gitCommit
  , gitIgnored
  , gitLogPaths
  , changedFiles
  , GitFileStatus(..)
  , parseGitStatus
  ) where

import Control.Exception (SomeException, try)
import Control.Monad (filterM)
import Data.Text (Text)
import qualified Data.Text as T
import System.Directory (doesPathExist, pathIsSymbolicLink)
import System.Exit (ExitCode(..))
import System.Process (readProcessWithExitCode)

data GitFileStatus = GitFileStatus
  { gfsStatus :: Text   -- e.g. "M", "A", "??", "D"
  , gfsPath   :: FilePath
  } deriving (Show, Eq)

-- | Run git, giving its error text (or its output, where git explains some
-- failures there instead) when it fails.
git :: [String] -> IO (Either Text String)
git args = do
  (code, out, err) <- readProcessWithExitCode "git" ("--literal-pathspecs" : args) ""
  pure $ case code of
    ExitSuccess   -> Right out
    ExitFailure _ -> Left (T.strip (T.pack (if null err then out else err)))

-- | The dirty files. Every new file is listed by itself (not just its new
-- folder), and a rename is a deletion and an addition.
gitStatus :: IO (Either Text [GitFileStatus])
gitStatus = fmap parseGitStatus <$>
  git ["status", "--porcelain", "-z", "--untracked-files=all", "--no-renames"]

-- | Parse git status --porcelain -z output: entries end with a NUL, and paths
-- are never quoted.
parseGitStatus :: String -> [GitFileStatus]
parseGitStatus out = case break (== '\0') out of
  ("", "")      -> []
  (entry, rest) -> [ GitFileStatus (T.strip (T.pack (take 2 entry))) (drop 3 entry)
                   | length entry > 3 ]
                   ++ parseGitStatus (drop 1 rest)

-- | Stage specific files, including deleted ones.
gitAdd :: [FilePath] -> IO (Either Text ())
gitAdd files = do
  present <- filterM exists files
  let gone = filter (`notElem` present) files
  added <- run present ["add", "--"]
  case added of
    Left err -> pure (Left err)
    Right () -> run gone ["rm", "--cached", "--quiet", "--ignore-unmatch", "--"]
  where
    run [] _      = pure (Right ())
    run fs args   = fmap (const ()) <$> git (args ++ fs)
    exists f = do
      there <- doesPathExist f
      link  <- try (pathIsSymbolicLink f) :: IO (Either SomeException Bool)
      pure (there || either (const False) id link)

-- | Commit exactly these files, whatever else is staged. Returns the short hash.
gitCommit :: String -> [FilePath] -> IO (Either Text Text)
gitCommit msg files = do
  result <- git (["commit", "--quiet", "-m", msg, "--"] ++ files)
  case result of
    Left err -> pure (Left err)
    Right _  -> fmap (T.strip . T.pack) <$> git ["rev-parse", "--short", "HEAD"]

-- | Where git keeps the log of this folder's HEAD, and the logs of the remotes'
-- branches (a folder).
gitLogPaths :: IO (Maybe (FilePath, FilePath))
gitLogPaths = do
  result <- git ["rev-parse", "--git-path", "logs/HEAD", "--git-path", "logs/refs/remotes"]
  pure $ case lines <$> result of
    Right [headLog, remotes] -> Just (headLog, remotes)
    _                        -> Nothing

-- | The files that differ between two commits; before the first commit is 000...
changedFiles :: Text -> Text -> IO [FilePath]
changedFiles old new = either (const []) (filter (not . null) . splitNul) <$> git args
  where
    args | T.all (== '0') old = ["diff-tree", "--root", "--no-commit-id", "--name-only", "-r", "-z", T.unpack new]
         | otherwise          = ["diff", "--name-only", "--no-renames", "-z", T.unpack old, T.unpack new, "--"]
    splitNul s = case break (== '\0') s of
      (a, [])     -> [a]
      (a, _:more) -> a : splitNul more

-- | Whether git ignores this file, or keeps it out of this repository (a file
-- in a submodule).
gitIgnored :: FilePath -> IO Bool
gitIgnored path = do
  -- Without --literal-pathspecs, which check-ignore doesn't support.
  (code, _, _) <- readProcessWithExitCode "git" ["check-ignore", "--quiet", "--", path] ""
  -- 0: ignored, 1: not ignored, 128: not in this repository
  pure (code /= ExitFailure 1)
