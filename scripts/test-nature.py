#!/usr/bin/env python3
import importlib.util
import unittest
from pathlib import Path

spec=importlib.util.spec_from_file_location('builder',Path(__file__).with_name('build-nature.py'))
b=importlib.util.module_from_spec(spec); spec.loader.exec_module(b)

class NatureDataTests(unittest.TestCase):
    def test_seed(self):
        rows=b.preview_rows()
        self.assertEqual(len(rows),len({r['scientific'] for r in rows}))
        self.assertTrue(all(b.valid_names(r['zh'],r['en'],r['scientific']) for r in rows))
        self.assertTrue(all(len(r['months'])==12 for r in rows))
    def test_sparse_history(self):
        prior=[1.0]*12
        self.assertEqual(b.season_weights([0]*12,[100]*12,prior),(prior,'neutral'))
    def test_season_peak(self):
        n=[1]*12; n[0]=80
        weights,source=b.season_weights(n,[100]*12,[1.0]*12)
        self.assertGreater(weights[0],weights[1]); self.assertLessEqual(max(weights),5)
        self.assertEqual(source,'historical-monthly-shrunk')
    def test_language_gate(self):
        self.assertFalse(b.valid_names('Night heron','Night heron','Nycticorax nycticorax'))
        self.assertFalse(b.valid_names('夜鹭','Nycticorax nycticorax','Nycticorax nycticorax'))
        self.assertTrue(b.valid_names('夜鹭','Black-crowned Night Heron','Nycticorax nycticorax'))
    def test_licenses(self):
        photo={'id':1,'url':'https://example.org/a.jpg','attribution':'Author','license_code':'cc-by-nc'}
        self.assertIsNone(b.photo_candidate({'default_photo':photo}))
        photo['license_code']='cc-by'
        self.assertEqual(b.photo_candidate({'default_photo':photo})['license'],'cc-by')
    def test_profile(self):
        self.assertEqual(b.profile_for({'ancestor_ids':[1,42]},'bird',[(42,'heron')]),'heron')
        self.assertEqual(b.profile_for({},'fish',[]),'fish')

if __name__=='__main__': unittest.main()
