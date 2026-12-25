-- | What a user chose for this computer, in all projects: a file of their own
-- (@~/.config/claude-collab/config.json@), never in a project's git. So nobody
-- gets an option because someone else they share a project with wanted it.
module ClaudeCollab.Config
  ( configPath
  , readOption
  , writeOption
  ) where

import Control.Exception (IOException, try)
import Data.Aeson
import Data.Aeson.Encode.Pretty (encodePretty)
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import System.Directory (XdgDirectory(XdgConfig), createDirectoryIfMissing, getXdgDirectory, renameFile)
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory, (</>), (<.>))

-- | @CLAUDE_COLLAB_CONFIG@ names another file.
configPath :: IO FilePath
configPath = lookupEnv "CLAUDE_COLLAB_CONFIG" >>= maybe ((</> "config.json") <$> getXdgDirectory XdgConfig "claude-collab") pure

readConfig :: IO (Either String Object)
readConfig = do
  path <- configPath
  content <- try (BS.readFile path) :: IO (Either IOException BS.ByteString)
  pure $ case content of
    Left _  -> Right KM.empty
    Right b -> either (\e -> Left (path ++ " can't be read: " ++ e)) Right (eitherDecodeStrict' b)

-- | An option's settings, or nothing when the file doesn't have it.
readOption :: FromJSON a => Key -> IO (Either String (Maybe a))
readOption key = do
  config <- readConfig
  path <- configPath
  pure $ config >>= \o -> case KM.lookup key o of
    Nothing -> Right Nothing
    Just v  -> case fromJSON v of
      Success a -> Right (Just a)
      Error e   -> Left (path ++ " can't be read: " ++ e)

-- | Change one option and keep the rest. A file that can't be read is left alone.
writeOption :: ToJSON a => Key -> a -> IO (Either String ())
writeOption key value = do
  config <- readConfig
  case config of
    Left e  -> pure (Left e)
    Right o -> do
      path <- configPath
      createDirectoryIfMissing True (takeDirectory path)
      BL.writeFile (path <.> "tmp") (encodePretty (KM.insert key (toJSON value) o) <> "\n")
      renameFile (path <.> "tmp") path
      pure (Right ())
